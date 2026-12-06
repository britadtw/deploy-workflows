# deploy.sh 端對端測試用的小 image
FROM busybox:1.37
ARG VERSION=dev
ARG MODE=ok
RUN mkdir -p /www && echo "$VERSION" > /www/index.html && echo "$MODE" > /mode
HEALTHCHECK --interval=2s --timeout=2s --start-period=1s --retries=2 \
  CMD [ "$(cat /mode)" != unhealthy ] && wget -qO- http://127.0.0.1:8080/ >/dev/null
CMD ["sh", "-c", "[ \"$(cat /mode)\" = crash ] && exit 1; exec httpd -f -p 8080 -h /www"]
