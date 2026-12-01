import logging
import threading
from contextlib import contextmanager

from ..settings import MODEL_FILE, SIMULINK_DIR

try:
    import matlab.engine as matlab_engine
except ImportError:  # The API and unit tests can start without MATLAB installed.
    matlab_engine = None

logger = logging.getLogger(__name__)

_engine = None
_operation_lock = threading.RLock()


class MatlabUnavailableError(RuntimeError):
    pass


def _raise_if_disconnected(engine, original_error):
    try:
        engine.version(nargout=1)
    except Exception:
        global _engine
        if _engine is engine:
            _engine = None
        logger.error("MATLAB Engine connection lost: %s", original_error)
        raise MatlabUnavailableError(
            "MATLAB 会话已断开。请重新打开 MATLAB 并共享引擎，再启动新实验。"
        ) from original_error


@contextmanager
def matlab_operation():
    # Coordinate trimming and tool callbacks, including manual sessions.
    with _operation_lock:
        try:
            yield
        except MatlabUnavailableError:
            raise
        except Exception as exc:
            if _engine is not None:
                _raise_if_disconnected(_engine, exc)
            raise


def get_engine():

    global _engine

    if _engine is not None:
        return _engine

    if matlab_engine is None:
        raise MatlabUnavailableError(
            "MATLAB Engine for Python is unavailable. Install it from the local "
            "MATLAB R2022a installation, start MATLAB, and run "
            "matlab.engine.shareEngine."
        )

    logger.info("Connecting MATLAB...")

    try:
        names = matlab_engine.find_matlab()
    except Exception as exc:
        raise MatlabUnavailableError(f"无法查找 MATLAB 共享会话：{exc}") from exc

    if not names:
        raise MatlabUnavailableError(
            "请先在MATLAB执行 matlab.engine.shareEngine"
        )

    last_error = None
    for name in names:
        try:
            engine = matlab_engine.connect_matlab(name)
            break
        except Exception as exc:
            last_error = exc
            logger.warning("Could not connect to MATLAB session %s: %s", name, exc)
    else:
        raise MatlabUnavailableError(
            "无法连接已发现的 MATLAB 共享会话。请打开 MATLAB 并执行 matlab.engine.shareEngine。"
        ) from last_error

    logger.info("MATLAB Engine connected to %s, loading %s", name, MODEL_FILE)
    try:
        engine.cd(str(SIMULINK_DIR), nargout=0)
        engine.load_system(str(MODEL_FILE), nargout=0)
    except Exception as exc:
        _raise_if_disconnected(engine, exc)
        raise
    _engine = engine

    logger.info("MATLAB Ready.")

    return _engine
