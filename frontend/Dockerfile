
FROM node:22-alpine AS build
WORKDIR /app
COPY package*.json ./
RUN npm ci --no-audit --no-fund
COPY . .
RUN npm run build

FROM nginx:1.27-alpine
RUN addgroup -S app 2>/dev/null || true \
  && adduser -S -G app app 2>/dev/null || true \
  && rm -f /etc/nginx/conf.d/default.conf \
  && mkdir -p /usr/share/nginx/html /var/cache/nginx /var/log/nginx /tmp/nginx \
  && chown -R app:app /usr/share/nginx /var/cache/nginx /var/log/nginx /tmp/nginx /etc/nginx
COPY --chown=app:app nginx.conf /etc/nginx/nginx.conf
COPY --from=build --chown=app:app /app/dist /usr/share/nginx/html
USER app
EXPOSE 8080
HEALTHCHECK --interval=5s --timeout=4s --retries=20 \
  CMD wget -q --spider http://127.0.0.1:8080/ || exit 1
ENTRYPOINT ["nginx", "-g", "daemon off;"]
