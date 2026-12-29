from calc.geo import rect, square


def test_square():
    assert square(3) == 9


def test_rect():
    assert rect(2, 4) == 8
