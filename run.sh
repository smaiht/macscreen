#!/bin/bash
# Запуск на маке: пересобирает, если код новее бинарника, показывает QR для телефона и запускает macscreen.
# Закрыть окно или Ctrl+C — стоп. Аргументы уходят в macscreen (например, --no-awake).
set -euo pipefail
cd "$(dirname "$0")"
if [ ! -x macscreen ] || [ -n "$(find Sources -name '*.swift' -newer macscreen)" ]; then ./build.sh; fi
./macscreen qr
exec ./macscreen "$@"
