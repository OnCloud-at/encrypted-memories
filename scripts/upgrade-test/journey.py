"""Run upgrade cases in order. Every missing observation or failed command is fatal."""


class JourneyError(RuntimeError):
    kind = 'journey assertion failed'


class SetupError(JourneyError):
    kind = 'test setup failed'


def run_cases(sources, points, execute):
    if not sources or not points:
        raise SetupError("The upgrade journey requires sources and interruption points")
    for source in sources:
        for point in points:
            execute(source, point)
