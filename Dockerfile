FROM nginx:stable-alpine
COPY <<'CONF' /etc/nginx/conf.d/default.conf
server {
    listen 80 default_server;
    server_name _;
    root /usr/share/nginx/html;
    index index.html;
    server_tokens off;
    absolute_redirect off;

    add_header X-Content-Type-Options nosniff always;
    add_header X-Frame-Options SAMEORIGIN always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;


    gzip on;
    gzip_vary on;
    gzip_comp_level 6;
    gzip_min_length 1024;
    gzip_types text/plain text/css text/xml application/javascript application/json application/manifest+json application/xml image/svg+xml;

    location / {
        try_files $uri $uri.html $uri/index.html $uri/ =404;
    }

    location ~ /\. {
        return 404;
    }

    error_page 404 /404.html;
}
CONF
RUN rm -rf /usr/share/nginx/html/*
COPY docs/ /usr/share/nginx/html/
EXPOSE 80
