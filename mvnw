#!/bin/sh
# ----------------------------------------------------------------------------
# Maven Wrapper POSIX Shell Script
# ----------------------------------------------------------------------------
DIR="$(cd "$(dirname "$0")" && pwd)"
MAVEN_VERSION="3.9.9"
MAVEN_HOME="$DIR/.mvn/wrapper/apache-maven-$MAVEN_VERSION"

if [ ! -x "$MAVEN_HOME/bin/mvn" ]; then
    echo "[INFO] Downloading Apache Maven $MAVEN_VERSION..."
    mkdir -p "$DIR/.mvn/wrapper"
    ZIP="$DIR/.mvn/wrapper/maven.zip"
    URL="https://repo.maven.apache.org/maven2/org/apache/maven/apache-maven/$MAVEN_VERSION/apache-maven-$MAVEN_VERSION-bin.zip"
    curl -fsSL -o "$ZIP" "$URL" || wget -qO "$ZIP" "$URL"
    unzip -q "$ZIP" -d "$DIR/.mvn/wrapper"
    rm -f "$ZIP"
    chmod +x "$MAVEN_HOME/bin/mvn"
fi

exec "$MAVEN_HOME/bin/mvn" "$@"
