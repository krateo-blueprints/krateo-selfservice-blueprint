### Added
- **The chart names what an install creates.** `chart/Chart.yaml` carries `krateo.io/creates` in the count form the Marketplace reads (`<count> <group>/<Kind>`), counted over the render with every optional input set, and a lint step holds it to that render.
