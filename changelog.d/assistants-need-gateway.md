### Changed
- **Assistants need the agent gateway.** The render reads the child installer values it has built and stops when `features.coreAgents` is on and `features.agentGateway` is off, or when a kagent controller `auth.mode` other than `trusted-proxy` is present (whatever the assistants' switch says). Assistants stay off by default.
