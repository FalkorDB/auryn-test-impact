from calc.slow import wait


def test_wait():
    assert wait() >= 0
