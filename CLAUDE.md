# Setup

```bash
apt-get update -qq && apt-get install -y -qq erlang elixir
```

## Soufflé (for Phase 5 Datalog tests)

```bash
# Build from source (requires cmake, bison, flex, libffi-dev, sqlite3)
apt-get install -y -qq cmake bison flex libffi-dev sqlite3
git clone --depth 1 --branch 2.4.1 https://github.com/souffle-lang/souffle.git /tmp/souffle-build
cd /tmp/souffle-build && cmake -S . -B build && cmake --build build -j$(nproc)
cp /tmp/souffle-build/build/src/souffle /usr/local/bin/souffle
```

# Running tests

```bash
mix test
```
