# PowerSync Service with Budgie's configuration built in, so the sync rules always
# ship with the schema they read (both images are built from the same commit).
#
#   docker build -t budget-powersync infra/powersync
#
# Secrets come from the environment (PS_SOURCE_URI, PS_STORAGE_URI, PS_JWKS_URI):
# see service.yaml. Development mounts this folder instead (infra/compose.dev.yml).
FROM journeyapps/powersync-service:1.31.1
COPY service.yaml sync-config.yaml /config/
ENV POWERSYNC_CONFIG_PATH=/config/service.yaml
HEALTHCHECK --interval=5s --timeout=3s --start-period=20s --retries=12 \
  CMD ["node", "-e", "fetch('http://localhost:8080/probes/liveness').then((r) => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]
CMD ["start", "-r", "unified"]
