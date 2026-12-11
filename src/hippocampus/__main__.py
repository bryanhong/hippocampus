import logging
import os
import sys

import uvicorn

from hippocampus.auth import Guard
from hippocampus.config import Config
from hippocampus.server import build_server


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
    cfg = Config.from_env()
    if cfg.token is None:
        # Fail closed: without a token, any web page could read every
        # stored conversation through localhost.
        sys.exit("TOKEN is unset. Run ./install, which writes it to .env.")
    app = Guard(build_server(cfg).http_app(), cfg.token, cfg.allowed_hosts)
    # In Docker the container listens on every interface and compose
    # publishes it on 127.0.0.1 only; the Mac app sets HOST=127.0.0.1.
    uvicorn.run(app, host=os.environ.get("HOST", "0.0.0.0"), port=int(os.environ.get("PORT", "8000")),
                log_level="info")


if __name__ == "__main__":
    main()
