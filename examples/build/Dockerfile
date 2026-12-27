FROM busybox:1.37
WORKDIR /www
COPY index.html .
# Runs again whenever index.html changes, so the page shows when the image was built.
RUN sed -i "s/BUILD_TIME/$(date -u)/" index.html
USER nobody
CMD ["httpd", "-f", "-p", "8080"]
