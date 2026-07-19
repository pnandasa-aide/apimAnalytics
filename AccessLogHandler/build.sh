#!/bin/bash
# Build script for AccessLogHandler
# Usage: ./build.sh [clean]
# Prerequisites: Java 8+ (JAVA_HOME or java in PATH)

set -e

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_DIR="$PROJECT_DIR/src"
LIB_DIR="$PROJECT_DIR/lib"
BUILD_DIR="$PROJECT_DIR/build"
JAR_NAME="AccessLogHandler.jar"

# Clean
if [ "$1" = "clean" ]; then
    echo "[*] Cleaning build directory..."
    rm -rf "$BUILD_DIR"
    echo "[✓] Cleaned"
    exit 0
fi

# Check Java
if ! command -v java &>/dev/null; then
    echo "[✗] Java not found. Set JAVA_HOME or add java to PATH."
    exit 1
fi

echo "[*] Using Java: $(java -version 2>&1 | head -1)"

# Verify lib dependencies
REQUIRED_LIBS=(
    "synapse-core_2.1.7.wso2v80.jar"
    "axis2_1.6.1.wso2v28.jar"
    "synapse-nhttp-transport_2.1.7.wso2v80.jar"
    "json_3.0.0.wso2v1.jar"
    "commons-logging-1.1.1.jar"
)

for lib in "${REQUIRED_LIBS[@]}"; do
    if [ ! -f "$LIB_DIR/$lib" ]; then
        echo "[✗] Missing dependency: $LIB_DIR/$lib"
        echo "    Copy from APIM installation:"
        echo "    cp /opt/stack/runtime/apim/repository/components/plugins/<jar> $LIB_DIR/"
        exit 1
    fi
done

# Build classpath
CP=""
for jar in "$LIB_DIR"/*.jar; do
    [ -n "$CP" ] && CP="$CP:"
    CP="$CP$jar"
done

# Create build directory
mkdir -p "$BUILD_DIR/classes"
BUILD_CLASSES="$BUILD_DIR/classes"

echo "[*] Compiling..."
javac -cp "$CP" \
    -d "$BUILD_CLASSES" \
    "$SRC_DIR/com/techberry/esb/log/handler/AccessLogHandler.java"

echo "[*] Packaging JAR..."
cd "$BUILD_CLASSES"
jar -cf "$BUILD_DIR/$JAR_NAME" com/
cd "$PROJECT_DIR"

echo "[✓] Build complete: $BUILD_DIR/$JAR_NAME"
ls -lh "$BUILD_DIR/$JAR_NAME"
