# ================================
# Build image
# ================================
FROM swift:5.8-jammy as build

# Install OS updates and, if needed, sqlite3
RUN export DEBIAN_FRONTEND=noninteractive DEBCONF_NONINTERACTIVE_SEEN=true \
    && apt-get -q update \
    && apt-get -q dist-upgrade -y\
    && rm -rf /var/lib/apt/lists/*

# Set up a build area
WORKDIR /build

# SwiftPM can open many concurrent HTTP/2 Git connections while resolving the
# Vapor dependency graph. Some hosted builders intermittently reject those
# connections with "expected flush after ref listing". Use HTTP/1.1 and let the
# resolver fetch repositories sequentially instead.
RUN git config --global http.version HTTP/1.1

# First just resolve dependencies.
# This creates a cached layer that can be reused
# as long as your Package.swift/Package.resolved
# files do not change.
COPY ./Package.* ./
RUN set -eu; \
    attempt=1; \
    while ! swift package resolve --disable-prefetching --jobs 2; do \
        if [ "$attempt" -ge 4 ]; then \
            echo "Swift package resolution failed after $attempt attempts." >&2; \
            exit 1; \
        fi; \
        echo "Swift package resolution attempt $attempt failed; retrying." >&2; \
        rm -rf .build/repositories /root/.cache/org.swift.swiftpm/repositories; \
        attempt=$((attempt + 1)); \
        sleep $((attempt * 5)); \
    done

# Copy entire repo into container
COPY . .

# Install necessary libraries for building
RUN apt-get update \
    && apt-get install -y openssl libssl-dev zlib1g-dev

# Build everything, with optimizations
RUN swift build -c release --static-swift-stdlib

# Switch to the staging area
WORKDIR /staging

# Copy main executable to staging area
RUN cp "$(swift build --package-path /build -c release --show-bin-path)/App" ./

# Copy resources bundled by SPM to staging area
RUN find -L "$(swift build --package-path /build -c release --show-bin-path)/" -regex '.*\.resources$' -exec cp -Ra {} ./ \;

# Copy any resources from the public directory and views directory if the directories exist
# Ensure that by default, neither the directory nor any of its contents are writable.
RUN [ -d /build/Public ] && { mv /build/Public ./Public && chmod -R a-w ./Public; } || true
RUN [ -d /build/Resources ] && { mv /build/Resources ./Resources && chmod -R a-w ./Resources; } || true

# ================================
# Run image
# ================================
FROM ubuntu:noble

# Make sure all system packages are up to date, and install only essential packages.
RUN export DEBIAN_FRONTEND=noninteractive DEBCONF_NONINTERACTIVE_SEEN=true \
    && apt-get -q update \
    && apt-get -q dist-upgrade -y \
    && apt-get -q install -y \
      ca-certificates \
      tzdata \
      libcurl4t64 \
      python3-venv \
      ffmpeg \
    && rm -r /var/lib/apt/lists/*

COPY Sources/App/Resources/Portrait/requirements.txt /tmp/portrait-requirements.txt
RUN python3 -m venv /opt/portrait-venv \
    && /opt/portrait-venv/bin/pip install --no-cache-dir -r /tmp/portrait-requirements.txt qrcode==8.2 reportlab==4.4.4 cryptography==46.0.5 \
    && rm /tmp/portrait-requirements.txt
ENV PLAYER_BACKGROUND_PYTHON=/opt/portrait-venv/bin/python

# Create a vapor user and group with /app as its home directory
RUN useradd --user-group --create-home --system --skel /dev/null --home-dir /app vapor

# Switch to the new home directory
WORKDIR /app

# Copy built executable and any staged resources from builder
COPY --from=build --chown=vapor:vapor /staging /app

# Ensure all further commands run as the vapor user
USER vapor:vapor

# Fail the image build if the installed interpreter cannot execute the bundled model.
RUN /opt/portrait-venv/bin/python /app/oekfbbackend_App.resources/Portrait/remove_background.py --check-runtime

# Let Docker bind to port 8080
EXPOSE 8080

# Start the Vapor service when the image is run, default to listening on 8080 in production environment
ENTRYPOINT ["./App"]
CMD ["serve", "--env", "production", "--hostname", "0.0.0.0", "--port", "8080"]
