FROM docker.io/library/alpine:latest
# The base image can lag behind the Alpine package repository: take the fixed packages from there.
RUN apk upgrade --no-cache
CMD ["true"]
