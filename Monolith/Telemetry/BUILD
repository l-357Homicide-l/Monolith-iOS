load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

# MARK: MONOLITH — Lightweight shared telemetry for App + NSE + TelegramCore.
# Zero Telegram dependencies; pure Foundation + Darwin.
swift_library(
    name = "MonolithTelemetry",
    module_name = "MonolithTelemetry",
    srcs = glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    visibility = [
        "//visibility:public",
    ],
)
