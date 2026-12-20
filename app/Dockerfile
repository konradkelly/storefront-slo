FROM maven:3.9.16-eclipse-temurin-21 AS build
WORKDIR /src
COPY pom.xml .
RUN mvn -q dependency:go-offline
COPY src ./src
RUN mvn -q package -DskipTests

# Ubuntu 24.04 (noble), pinned explicitly. The default tag moved to Ubuntu 26.04, whose base image adds Canonical's
# pebble service manager: a Go binary this app never runs, built with a Go version that has open HIGH CVEs
# (2026-10-12), which fails the release gate. Same JRE either way.
FROM eclipse-temurin:21.0.12.1_1-jre-noble
# All of Ubuntu's updates, because the base image lags behind them and a fixed HIGH CVE fails the release gate. Naming
# only the packages that failed the scan broke the release again each time the next one turned up (apt, glibc, then
# login and passwd: CVE-2026-150246). The price: two builds of one commit can hold different package versions. The
# scan still decides what ships, and each release's SBOM lists what it got.
RUN apt-get update \
  && apt-get upgrade --yes --no-install-recommends \
  && rm -rf /var/lib/apt/lists/*
# Numeric UID so Kubernetes can verify runAsNonRoot without resolving a username.
RUN useradd --system --uid 10001 --no-create-home storefront
WORKDIR /app
COPY --from=build /src/target/storefront-api-0.1.0.jar app.jar
USER 10001
EXPOSE 8080
ENTRYPOINT ["java", "-jar", "app.jar"]
