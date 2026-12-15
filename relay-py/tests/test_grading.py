"""Which practice answers are right: the table of cases behind app/grading.py. No relay, no database."""

import pytest

from app.grading import grade

# (the stored answer, what was typed)
RIGHT = [
    # only symbols: compared by its symbols, typed on a keyboard or printed
    ("<", "<"),
    ("≤", "<="),
    ("≥", ">="),
    ("≠", "!="),
    ("→", "->"),
    ("←", "<-"),
    ('"', "“"),
    ("'", "’"),
    ("¨", " ¨"),
    ("!", "!"),
    ("-∞", " − ∞ "),
    # a minus sign counts, however it is written
    ("-5", "−5"),
    ("-5", "- 5"),
    ("-5", "(-5)"),
    ("5", "+5"),
    ("-5°C", "-5 °C"),
    ("x=-5", "x = -5"),
    ("10⁻³", "10^-3"),
    ("10^-3", "10^(-3)"),
    ("-0.5", "-.5"),
    ("m·s⁻²", "m.s-2"),
    ("mol·L-1", "mol.L-1"),
    ("x < -5", "x<-5"),
    ("SO₄²⁻", "SO42-"),  # a charge, a blood group
    ("O-", "O −"),
    ("-sin(x)", "−sin x"),
    ("il fait -5", "Il fait −5."),
    # a dash after a word joins: a space, or another dash, is as good
    ("1939–1945", "1939-1945"),
    ("1939 1945", "1939-1945"),
    ("1939-1945", "1939 -1945"),
    ("porte-avions", "porte avions"),
    ("5%-10%", "5-10 %"),
    ("a-b", "a − b"),
    ("-ment", "ment"),  # the ending of a word, not a negative
    # operators between words
    ("a + b", "a+b"),
    ("x ≤ 5", "x<=5"),
    ("x ⩽ 5", "x <= 5"),
    ("±5", "+/-5"),
    ("√2", "sqrt(2)"),
    ("A → B", "A->B"),
    ("p ⇒ q", "p => q"),
    ("p ⇔ q", "p <=> q"),
    ("A ↔ B", "A <-> B"),
    ("C++", "c ++."),
    ("<p>", "p"),  # a tag is a word between brackets
    # words: case, accents, ligatures, punctuation, spaces, full-width forms
    ("3.14", "3,14"),
    ("1,000", "1 000"),
    ("14/07/1789", "14-07-1789"),
    ("km²", "km2"),
    ("Saint-Étienne", "saint etienne"),
    ("Molière", "moliere"),
    ("cœur", "coeur"),
    ("l’été", "L'ETE !"),
    ("北京", "北京。"),
    ("5", "５"),
    ("한국", "\u1112\u1161\u11ab\u1100\u116e\u11a8"),
    ("が", "か\u3099"),
    ("हिन्दी", " हिन्दी."),
    ("Αθήνα", "ΑΘΗΝΑ"),
    ("ёлка", "елка"),
    ("كِتاب", "كتاب"),
    ("שָׁלוֹם", "שלום"),
]
WRONG = [
    # only symbols
    ("<", ">"),
    ("≠", "="),
    ("≤", "<"),
    ("!", "?"),
    ("<", "x"),
    ("<", ""),
    # the sign of a number, a letter or an expression
    ("-5", "5"),
    ("5", "-5"),
    ("-5 °C", "5 °C"),
    ("-x", "x"),
    ("-$5", "$5"),
    ("x = -5", "x = 5"),
    ("-sin(x)", "sin(x)"),
    ("-(x+1)", "x+1"),
    ("10^-3", "10^3"),
    ("10⁻³", "10³"),
    ("x-1", "x^-1"),
    ("de -5 à 3", "de 5 à 3"),
    ("2 + -3", "2 + 3"),
    ("]-5;5[", "]5;5["),
    ("x → -1", "x -> 1"),
    ("x ⇒ -1", "x ⇒ 1"),
    ("x ≈ -5", "x ≈ 5"),
    ("~ -5", "~ 5"),
    ("3·-2", "3·2"),
    ("-10 à -5", "-10 à 5"),
    ("à -5 °C", "à 5 °C"),
    ("x → -∞", "x → ∞"),
    ("x → ∞", "x"),
    ("]-∞; 5]", "]∞; 5]"),
    # a charge, a blood group
    ("O-", "O"),
    ("O-", "O+"),
    ("e⁻", "e"),
    ("SO₄²⁻", "SO₄²"),
    ("i--", "i"),
    # the operators
    ("a+b", "a-b"),
    ("x<5", "x>5"),
    ("x ≤ 5", "x < 5"),
    ("x = 5", "x == 5"),
    ("x ≠ 5", "x = 5"),
    ("C++", "C"),
    ("±5", "5"),
    ("√2", "2"),
    # the words
    ("3.14", "314"),
    ("5", ".5"),
    ("北京", "南京"),
    ("がく", "かく"),
    ("की", "का"),
    ("Molière", "Racine"),
    ("Molière", ""),
    ("Molière", "   "),
    ("-5", "-"),
]


def blank(answer: str) -> dict:
    """A blank with one right answer.

    The tests with a blank to fill in make their question here and hand it straight to `grade`, so no relay and no
    database are needed. In service the same four fields come from the `questions` table, where `finish_ask` has put
    what the model wrote.

    Args:
        answer (str): As the model wrote it.

    Returns:
        dict: What grade() reads of a question.
    """
    return {"kind": "blank", "answer": answer, "answer_text": answer, "accepted": []}


@pytest.mark.parametrize("answer, given", RIGHT)
def test_right(answer, given):
    """Another way to write the same answer is right, whichever of the two was stored.

    Each pair of `RIGHT` is a run of its own, so a failure names the pair. `grade` brings both sides into one form with
    `normalize` and compares them. Both directions are tried because the model may have written either spelling. A pair
    that failed would mean that the practice page marks a right answer as wrong.

    Args:
        answer (str): The stored answer.
        given (str): What was typed.
    """
    assert grade(blank(answer), given) and grade(blank(given), answer)


@pytest.mark.parametrize("answer, given", WRONG)
def test_wrong(answer, given):
    """Another answer is wrong, whichever of the two was stored.

    The pairs of `WRONG` differ in something that changes the meaning, often in a single sign. They are the other side
    of `RIGHT`: whoever makes `normalize` more forgiving for one case sees here what else would slip through. On the
    practice page such an answer would then count as right, and `practice_attempt` would store it so.

    Args:
        answer (str): The stored answer.
        given (str): What was typed.
    """
    assert not grade(blank(answer), given) and not grade(blank(given), answer)


def test_the_answer_itself_is_right():
    """Every stored answer of the table is right when it is typed as it is.

    One test goes through both tables, the stored answer and the typed one of each pair. It finds what `test_wrong`
    alone would miss: an answer that `normalize` reduces to nothing is wrong against everything, itself included. The
    page would then mark an answer wrong and show the very same one as the right one.
    """
    for answer, given in RIGHT + WRONG:
        assert grade(blank(answer), answer) and (not given.strip() or grade(blank(given), given)), (answer, given)


def test_a_choice_is_compared_by_its_label():
    """Case and punctuation of a label do not count. Another letter, the choice's text or nothing is wrong.

    On the practice page a choice is a button that sends its label, and an empty text goes out when the time is up.
    `practice_attempt` hands either to `grade`, which looks only at `answer` for this kind of question, so `answer_text`
    stands here without effect. That is why the text of the right choice is still a wrong answer.
    """
    mcq = {"kind": "mcq", "answer": "B", "answer_text": "Canberra", "accepted": []}
    assert grade(mcq, " b.") and grade(mcq, "B") and grade({**mcq, "answer": "A"}, "a")
    assert grade(mcq, "B-") and grade({**mcq, "answer": "B-"}, "B")  # as some papers print it: no minus there
    assert not grade(mcq, "C") and not grade(mcq, "Canberra") and not grade(mcq, "")


def test_an_accepted_spelling_is_right():
    """Any entry of `accepted` counts, and an empty one accepts nothing.

    The question is one of `blank` with a list of `accepted` forms, which the model writes into its review of an ask.
    `grade` brings each entry into the common form and looks whether the typed one is among them. Two entries are empty
    on purpose: if they counted, an answer left empty would be right.
    """
    question = {**blank("≤"), "accepted": ["inférieur ou égal", "", " "]}
    assert grade(question, "INFERIEUR OU EGAL") and grade(question, "<=")
    assert not grade(question, "") and not grade(question, " ") and not grade(question, "inférieur")
