# Changelog

All notable changes to the AIVory Monitor Ruby Agent will be documented in this file.

This project adheres to [Semantic Versioning](https://semver.org/).

## [0.2.0] - 2026-12-23

### Added
- `AIVoryMonitor.flush(timeout = 3)`; the agent flushes at exit and on shutdown
- Removal of secrets from messages, variables and context before the send

### Changed
- Reconnect has no attempt limit (backoff up to 60 s); only a rejected key or shutdown stops it
- The connection runs in its own thread and does not block `init`
- Default variable depth is 3, with a limit of 1000 values

### Fixed
- A lost connection was not detected, and messages were lost on send errors
- Exception variables were sent as object strings
- The agent reported its own network errors
- TLS connections use the default certificate store and check the host name

## [0.1.1] - 2026-02-27

### Changed
- Updated WebSocket endpoint to `wss://api.aivory.net/monitor/agent`

## [0.1.0] - 2026-02-16

### Added
- Automatic exception capture via at_exit hooks
- Thread.report_on_exception integration
- Manual exception capture API
- User and custom context enrichment
- WebSocket transport via websocket-client-simple
- Configurable sampling rate and capture depth
- Environment variable and programmatic configuration
- Ruby 2.7+ support
