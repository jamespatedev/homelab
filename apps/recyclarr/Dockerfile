FROM ghcr.io/recyclarr/recyclarr:9.3.0@sha256:a6fc5ce8b9597e05d525520812dfc9fad6e589929fc63de714ed3336894601eb
# Config is read-only and comes from git; state and data are volumes (stacks/media.yaml).
COPY recyclarr.yml settings.yml /recyclarr/
ENV RECYCLARR_CONFIG_DIR=/recyclarr RECYCLARR_STATE_DIR=/state RECYCLARR_DATA_DIR=/data
