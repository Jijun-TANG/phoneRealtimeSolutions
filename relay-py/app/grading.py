"""Is a practice answer right? No model call."""

from __future__ import annotations

import re
import unicodedata

# The same thing written in two ways, longest first: on a keyboard, and printed. Every dash becomes "-".
SPELLINGS = {
    **{"+/-": "±", "<=>": "⇔", "<->": "↔", "<=": "≤", ">=": "≥", "!=": "≠", "->": "→", "=>": "⇒"},
    **{"⩽": "≤", "≦": "≤", "⩾": "≥", "≧": "≥", "sqrt": "√", "œ": "oe", "æ": "ae"},
    **{"‘": "'", "’": "'", "“": '"', "”": '"'},
    **dict.fromkeys("‐‒–—―−", "-"),
    "←": "<-",  # not the other way round: x<-5 is x < -5
}
SPELLING = re.compile("|".join(map(re.escape, SPELLINGS)))
# The combining classes of the marks that do not count: Hebrew and Arabic vowels, then accents. The others make another
# letter (か, が) or another symbol (=, ≠).
ACCENTS = {*range(10, 37), *range(202, 241)}
TAG = re.compile(r"</?(\w+)\s*/?>")  # <p>, <br />: brackets, not "less than"
UNIT = re.compile(r"(?<=[.·⋅])([^\W\d_]+)-(?=\d)")  # m.s-1 is m.s^-1
LEADING_POINT = re.compile(r"(?<![\w.,])(?<!\w\s)[.,](?=\d)")  # .5 is 0.5
OPERATORS = "+<=>≠≤≥±√∞"  # they count between words too
MATH = re.compile(rf"\d|\b[^\W_]\b|[{OPERATORS}]")  # a number, a letter alone, an operator
# The plus or minus of a number or an expression. After a word any other dash joins: porte-avions, 1939-1945, a - b.
# From ← to ⋿ Unicode has every arrow and mathematical operator.
SIGN = re.compile(
    r"""(?: ^ | (?<=[+<=>±~·×÷*/^:;,|([{\]«"'←-⋿])            # at the start, after a symbol (]-5;5[ too),
          | (?: (?<=[^\W\d_]{2}) | (?<=\ba) ) (?=\s+[+-]\d) )  # or stuck to a number after a word: "il fait -5"
        \s* ([+-]) [\s(\[|$€£]* (?=[\w√∞+-]|[.,]\d)""",
    re.VERBOSE,
)


def normalize(text: str) -> str:
    """Reduce an answer to what counts when it is checked.

    With a number or a letter of any language in it, an answer is its words, the operators between them and the minus
    signs: case, accents, punctuation and extra spaces do not count. Made only of symbols, it is those symbols.

    `grade` sends both sides through this: what the person gave, and every answer that counts as right. After a wrong
    choice `practice_attempt` uses it once more, to find the chosen label among the choices and tell its key error. The
    result lives only for the comparison: the table `attempts` keeps the answer as it was given.

    Args:
        text (str): An answer, typed by someone or written by the model.

    Returns:
        str: The form to compare: `porte avions`, `x = −5`, `≤`. Empty when the answer was.
    """
    # x² is read x2, but the minus of a superscript keeps its place: 10⁻³ is 10^-3, not 10 - 3.
    text = unicodedata.normalize("NFKD", text.replace("⁻", "^-")).casefold()
    if any(ch.isalnum() for ch in text):  # "¨" alone is an answer
        text = "".join(ch for ch in text if unicodedata.combining(ch) not in ACCENTS)
    text = SPELLING.sub(lambda found: SPELLINGS[found[0]], unicodedata.normalize("NFC", text))
    if not any(ch.isalnum() for ch in text):
        return "".join(text.split())
    text = TAG.sub(r" \1 ", text)
    if MATH.search(text):  # without any, a dash in front is no minus: "-ment" is the ending of a word
        text = UNIT.sub(r"\1^-", text)
        text = SIGN.sub(lambda sign: " −" if sign[1] == "-" else " ", text)
        text = re.sub(r"(?<=[\w^])\s*-(?=\W*$)", " −", text)  # O-, SO₄²⁻
        text = LEADING_POINT.sub("0.", text)
    text = re.sub(rf"([{OPERATORS}])", r" \1 ", text)
    # M: the marks that are part of a word, such as the vowels of Hindi and Thai.
    kept = (ch if ch in OPERATORS + "−_" or unicodedata.category(ch)[0] in "LNM" else " " for ch in text)
    return " ".join("".join(kept).split())


def grade(question: dict, given: str) -> bool:
    """Decide whether a practice answer is right.

    A choice is compared by its label. A blank accepts the answer, its full text and every variant the model listed.

    `practice_attempt` calls this between two round trips to the database: `get_question` has read the question, and
    `insert_attempt` then stores the answer with the verdict. From there the verdict counts in `practice_stats`, and
    `next_question` brings a question back sooner when its last answer was wrong. There is nothing to wait for in here,
    so it runs right on the event loop, the one thread on which all requests take turns. `tests/test_grading.py` holds
    the table of answers that must pass and of those that must not.

    Args:
        question (dict): The stored question: `kind`, `answer`, `answer_text`, `accepted`.
        given (str): The label of a choice, or what was typed. Empty when the time ran out.

    Returns:
        bool: True for a right answer. An empty one is always wrong.
    """
    # ponytail: naive normalised match. It takes for the same 10² and 102, 3/4 and 3.4, a * b and a / b, ]0;1[ and
    # [0;1], -pi and pi, Cl- and Cl, C# and C. It takes for different 1000 and 1 000, x² and x^2, m s⁻¹ and m s-1,
    # 2·x - 1 and 2·x-1, 2ab - 3 and 2ab -3, COVID-19 and COVID -19, the ending -s and s, "- l'été" and l'été. Upgrade
    # to embedding similarity or an LLM grader if correct answers get rejected.
    got = normalize(given)
    if not got:
        return False
    if question["kind"] == "mcq":  # "B-" is the label B, as some papers print it
        return got.rstrip("− ") == normalize(question["answer"]).rstrip("− ")
    accepted = [question["answer"], question["answer_text"], *question["accepted"]]
    return got in {normalize(a) for a in accepted if a}
