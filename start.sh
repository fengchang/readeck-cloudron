#!/bin/bash

set -eu

readonly DATA_DIR=/app/data
readonly CONFIG="${DATA_DIR}/config.toml"
readonly MARKER="${DATA_DIR}/.initialized"
readonly BIN=/app/code/readeck

# Readeck resolves `data_directory` relative to its working directory, and the
# config it generates keeps that value relative ("data"). Running from /app/data
# therefore places the SQLite database, the per-bookmark archive ZIPs and the
# content-scripts directory that Readeck writes at runtime all inside Cloudron's
# backed-up volume — without baking an absolute path into config.toml, which would
# break a restore onto a host with a different layout.
cd "${DATA_DIR}"

mkdir -p "${DATA_DIR}/data"
chown -R cloudron:cloudron "${DATA_DIR}"

# The marker guard is load-bearing, not cosmetic — do not "simplify" it away by
# making the command below idempotent-looking. `readeck user` does not fail on an
# existing user: it returns {"status":"update"} and RESETS THE PASSWORD. Without
# the guard, every container restart would silently revert the admin password to
# the packaged default below, quietly undoing the password change the post-install
# message tells the user to make.
if [[ ! -f "${MARKER}" ]]; then
    echo "==> First run: initialising Readeck"

    # `readeck user` bootstraps the whole installation on its own: it writes
    # config.toml with a freshly generated secret_key, creates data/, and applies
    # every schema migration. No separate init or migrate step is needed.
    #
    # This has to happen before the server starts. Readeck decides whether to serve
    # the /onboarding screen at process start; creating a user while the server is
    # already running does not clear that redirect until it restarts, which would
    # leave a freshly installed app stuck on onboarding for its entire first boot.
    #
    # The `env:` form keeps the password out of the process table.
    READECK_INITIAL_PASSWORD='changeme' \
        gosu cloudron:cloudron "${BIN}" user \
            -config "${CONFIG}" \
            -user admin \
            -email "admin@${CLOUDRON_APP_DOMAIN}" \
            -password env:READECK_INITIAL_PASSWORD \
            -group admin \
            -json

    touch "${MARKER}"
    chown cloudron:cloudron "${MARKER}"

    echo "==> Initialisation complete"
fi

# ---------------------------------------------------------------------------
# Configuration
#
# Readeck reads env vars on every start and they take precedence over config.toml,
# so everything that can change over the app's life is set here rather than
# persisted. config.toml is generated once by Readeck (on the first `readeck user`
# run above, including the secret_key) and is never rewritten by Readeck or by us.
#
# BEFORE ADDING ANYTHING HERE: env var names are NOT derivable from the TOML
# section names. Each one comes from an explicit `env:` struct tag in the Readeck
# binary, and several disagree with their section. Guessing yields a variable that
# is silently ignored — no warning, no startup error, the setting just never
# applies. Verified against 0.22.3:
#
#   [main]     -> no prefix at all   READECK_LOG_LEVEL, READECK_SECRET_KEY,
#                                    READECK_DATA_DIRECTORY, READECK_LOG_FORMAT
#                                    (READECK_MAIN_* is silently ignored)
#   [server]   -> SERVER_ prefix     READECK_SERVER_HOST/PORT/PREFIX/BASE_URL
#   [server]   -> EXCEPT these two, which carry no prefix:
#                                    READECK_ALLOWED_HOSTS, READECK_TRUSTED_PROXIES
#   [email]    -> MAIL_ prefix       READECK_MAIL_HOST/PORT/USERNAME/PASSWORD/
#                                    ENCRYPTION/FROM/FROMNOREPLY/INSECURE/DEBUG
#                                    (READECK_EMAIL_* is silently ignored)
#   [database] -> DATABASE_ prefix   READECK_DATABASE_SOURCE
#
# To confirm a name against a new Readeck version, extract the tags from the
# binary rather than trusting the docs:
#   strings /app/code/readeck | grep -o 'env:"[A-Z_,a-z]*"' | sort -u
# ---------------------------------------------------------------------------

export READECK_SERVER_HOST=0.0.0.0
export READECK_SERVER_PORT=8000
export READECK_SERVER_PREFIX=/
export READECK_LOG_LEVEL=info

# Cloudron's log viewer is plain text; JSON here would be unreadable.
export READECK_LOG_FORMAT=text

# Recomputed from the current domain on every start, never persisted. Cloudron
# users can relocate an app to a different subdomain long after install, and a
# value captured at install time is the classic silent breakage for this class of
# package.
#
# Testing against 0.22.3 found allowed_hosts is not actually enforced: with it set
# both here and directly in config.toml, a request carrying a completely unrelated
# Host header still returned 200 and completed a login POST. So this is insurance
# rather than a load-bearing setting — it costs nothing and makes the package
# correct the day upstream starts enforcing it. Do not rely on it for security.
export READECK_ALLOWED_HOSTS="${CLOUDRON_APP_DOMAIN}"

# Readeck honours X-Forwarded-Proto from Cloudron's proxy even without this, but
# set it explicitly rather than depending on an undocumented default.
export READECK_USE_X_FORWARDED=true

# READECK_TRUSTED_PROXIES is deliberately not set. Readeck already honours
# X-Forwarded-Proto from Cloudron's reverse proxy with the default trusted set,
# and pinning a Docker bridge CIDR that does not match the host's actual network
# would stop it trusting the real proxy — turning every generated URL back to
# http:// with no error to explain why.
#
# READECK_SERVER_BASE_URL is deliberately not set either. Setting base_url makes it
# the only valid URL and causes reverse-proxy-supplied information to be ignored,
# which would break the domain-relocation case above.
#
# READECK_SECRET_KEY is deliberately not set, and must never be. It overrides the
# value Readeck generated into config.toml on first run, and changing it
# invalidates every session and API token — on every update, for every user.

# Mail. Enables two features, both of which fail silently when unconfigured rather
# than reporting an error: password recovery, and share-by-email, which delivers an
# article to an e-reader as EPUB or HTML. Without these set, both UI affordances
# simply vanish and /bookmarks/<id>/share/email returns 403.
#
# Every MAIL_* tag carries `,unset`, so Readeck removes these from its own
# environment once read and the SMTP password does not reach anything it spawns.
# starttls matches what Cloudron's relay offers on 2525; READECK_MAIL_INSECURE and
# READECK_MAIL_DEBUG are the escape hatches if delivery ever needs diagnosing.
if [[ -n "${CLOUDRON_MAIL_SMTP_SERVER:-}" ]]; then
    export READECK_MAIL_HOST="${CLOUDRON_MAIL_SMTP_SERVER}"
    export READECK_MAIL_PORT="${CLOUDRON_MAIL_SMTP_PORT:-2525}"
    export READECK_MAIL_USERNAME="${CLOUDRON_MAIL_SMTP_USERNAME:-}"
    export READECK_MAIL_PASSWORD="${CLOUDRON_MAIL_SMTP_PASSWORD:-}"
    export READECK_MAIL_ENCRYPTION=starttls
    export READECK_MAIL_FROM="${CLOUDRON_MAIL_FROM:-no-reply@${CLOUDRON_APP_DOMAIN}}"
    export READECK_MAIL_FROMNOREPLY="${CLOUDRON_MAIL_FROM:-no-reply@${CLOUDRON_APP_DOMAIN}}"
else
    echo "==> sendmail addon not configured; password recovery and share-by-email will be unavailable"
fi

echo "==> Starting Readeck on ${CLOUDRON_APP_DOMAIN}"

# exec so Readeck becomes the direct successor of PID 1 and receives Cloudron's
# stop signals itself, letting SQLite check-point its WAL cleanly on shutdown.
exec gosu cloudron:cloudron "${BIN}" serve -config "${CONFIG}"
