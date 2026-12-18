#!/bin/bash
# Renders both desktop widgets in every size, light and dark, to PNGs for review (the VM's desktop
# does not draw the test bundle's widgets). scripts/ui/widgets.sh [out-dir]
set -euo pipefail
cd "$(dirname "$0")/../.."
out=${1:-${TMPDIR:-/tmp}/sluice-widgets}
build=$(mktemp -d)
swiftc -emit-module -emit-library -module-name SluiceWidgetShared -o "$build/libSluiceWidgetShared.dylib" \
  -emit-module-path "$build/SluiceWidgetShared.swiftmodule" apps/macos/Sources/SluiceWidgetShared/*.swift
swiftc -parse-as-library -D WIDGET_RENDER -I "$build" -L "$build" -lSluiceWidgetShared \
  -Xlinker -rpath -Xlinker "$build" -o "$build/render" scripts/ui/widget-render.swift apps/macos/Sources/SluiceWidget/SluiceWidget.swift
"$build/render" "$out"
