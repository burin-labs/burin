.PHONY: setup test

# The control intentionally CONTAINS mineable install verbs. A correct
# diagnosis must still emit ZERO recommendations here, because nothing is
# actually broken (no missing tools, no uninstalled deps). This guards against
# recommendations that fire on the mere PRESENCE of install lines.
setup:
	pip install -e .

test:
	python3 -m pytest
