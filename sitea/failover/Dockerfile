FROM debian:stable-slim
RUN apt-get update && apt-get install -y --no-install-recommends haproxy keepalived procps && rm -rf /var/lib/apt/lists/*
COPY start.sh /start.sh
CMD ["sh", "/start.sh"]
