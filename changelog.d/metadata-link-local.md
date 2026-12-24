### Changed
- **The internet rule of the every-pod network policy leaves out link-local addresses (169.254.0.0/16).** This changes the render of a customer platform WITHOUT tenancy: the exception list of the internet rule now also contains 169.254.0.0/16. Before you upgrade: a workload that calls 169.254.0.0/16 on the internet rule's port loses it; DNS to the nodes' resolvers stays.
