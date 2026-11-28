from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path

app_path = Path(__file__).with_name("live-monitoring.py")

spec = spec_from_file_location("live_monitoring", app_path)

if spec is None or spec.loader is None:
    raise ImportError(f"Cannot load application: {app_path}")

module = module_from_spec(spec)
spec.loader.exec_module(module)

app = module.app
