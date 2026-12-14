# The PowerSync Service with Budget's configuration baked in, so a server
# needs only the compose file and its .env (deploy/vps/docker-compose.yml).
# Build context: this directory  (docker build -f powersync/Dockerfile powersync)
# Local development mounts the same files instead (docker-compose.yml).
FROM journeyapps/powersync-service:1.31.1
COPY service.yaml sync-config.yaml /config/
ENV POWERSYNC_CONFIG_PATH=/config/service.yaml
HEALTHCHECK --interval=10s --timeout=3s --start-period=30s --retries=3 \
  CMD ["node", "-e", "fetch('http://localhost:8080/probes/liveness').then(r => process.exit(r.ok ? 0 : 1)).catch(() => process.exit(1))"]
# One process: the sync API and replication.
CMD ["start", "-r", "unified"]
