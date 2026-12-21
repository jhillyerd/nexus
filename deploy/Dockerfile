FROM nixos/nix:2.36.1

# Pinned to the nix version proven to build this flake — `latest` moves
# under you and can break evaluation on any future `up -d --build`.
# (Flake inputs stay pinned by flake.lock.)

# Enable flakes in the image's nix (experimental off by default there).
RUN echo "experimental-features = nix-command flakes" >> /etc/nix/nix.conf

# Only the package inputs the nix build reads land in the build context
# (.dockerignore trims the rest — no build artifacts, .git, e2e, or docs).
COPY . /src
WORKDIR /src

# Build the packaged server (`nix build .#nexus`), then materialize the
# output tree at /opt/nexus. `nix build` writes the flake's `result`
# symlink only when the store is writable, so the output path is
# captured from `--print-out-paths` and copied out with `cp -rL`. The nix
# wrappers embed their own store paths, so the tree runs standalone.
RUN mkdir -p /opt/nexus && \
    OUT=$(nix build --no-link --print-out-paths \
      --extra-experimental-features nix-command \
      --extra-experimental-features flakes .#nexus) && \
    cp -rL "$OUT"/. /opt/nexus/ && \
    rm -rf /src

ENV NEXUS_MIGRATIONS_DIR=/opt/nexus/share/nexus/sql/migrations

EXPOSE 8080
CMD ["/opt/nexus/bin/nexus"]