# Read-only Base gap watcher. Build from the repo root:
#   docker build -f deploy/base-watch/Dockerfile -t base-watch .
FROM python:3.12-slim
RUN useradd --create-home --uid 10001 watch
WORKDIR /app
COPY scanner/base/base_scan.py scanner/base/watch.py scanner/base/BasePoolLens.initcode.hex ./
ENV LOG_DIR=/data PYTHONUNBUFFERED=1
RUN mkdir /data && chown watch /data
USER watch
VOLUME /data
ENTRYPOINT ["python3", "/app/watch.py"]
