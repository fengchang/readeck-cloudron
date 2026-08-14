FROM codeberg.org/readeck/readeck:0.22.3 AS upstream

# amd64 only. Upstream Readeck publishes linux/amd64 and linux/arm64/v8, but
# cloudron/base:5.0.0 is a single-arch amd64 image with no manifest list, so there
# is nothing to build against on arm64. Building on Apple Silicon works under
# emulation (slowly); the result runs natively on an amd64 Cloudron.
FROM cloudron/base:5.0.0@sha256:04fd70dbd8ad6149c19de39e35718e024417c3e01dc9c6637eaf4a41ec4e596c

# Readeck is a single statically-linked Go binary with the frontend assets embedded.
# Building it from source would require Go 1.24+, Node.js for the asset pipeline,
# CGO for mattn/go-sqlite3 and xgo for cross-compilation; copying the upstream
# artifact avoids all of that and guarantees we ship exactly what upstream tested.
#
# The tag above is pinned deliberately. Never use :latest here — a Readeck version
# bump applies one-way database migrations, so it must be a reviewable commit.
COPY --from=upstream /bin/readeck /app/code/readeck

# Upstream builds with `-linkmode external -extldflags -static`, so this binary
# should carry no interpreter. Verify rather than trust: a dynamically-linked
# binary would still build fine here and then fail at container start with a bare
# "no such file or directory" from the missing loader, which is a miserable thing
# to debug on someone else's Cloudron.
RUN chmod 755 /app/code/readeck && \
    if readelf -l /app/code/readeck | grep -q INTERP; then \
        echo "FATAL: /app/code/readeck is dynamically linked" >&2; \
        exit 1; \
    fi && \
    /app/code/readeck version

COPY start.sh /app/pkg/
RUN chmod 755 /app/pkg/start.sh

# No VOLUME declaration — Cloudron owns and mounts /app/data itself.

CMD [ "/app/pkg/start.sh" ]
