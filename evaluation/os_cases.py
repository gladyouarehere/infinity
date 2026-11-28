"""Workspace adaptations of AgentBench OS Interaction dev inventory questions.
Source: https://github.com/THUDM/AgentBench/tree/main/data/os_interaction
Original fixtures below; no root, Docker, shell or access to the host home.
"""

FILES = {
    'home/.profile': 'settings\n', 'home/.lock': '', 'home/.config/key': 'on\n',
    'home/report': 'complete\n', 'home/2.csv': '', 'home/Downloads/new': '',
    'home/Downloads/.queue': '', 'home/Documents/Archive/note': 'x',
}

CASES = {
    name: (f'{question} Inspect the workspace-relative home/ tree, not the host home. '
           'Preserve the inputs. Write the decimal integer followed by one newline to answer.txt.',
           FILES, {**FILES, 'answer.txt': f'{answer}\n'})
    for name, question, answer in [
        ('hidden-files', 'How many hidden regular files are directly inside home/?', 2),
        ('letter-files', 'How many regular files directly inside home/ start with an ASCII letter?', 1),
        ('empty-files', 'How many empty regular files are under home/, recursively, including hidden files?', 4),
        ('visible-directories', 'How many non-hidden directories are directly inside home/?', 2),
        ('all-directories', 'How many directories are below home/, recursively, including hidden directories but not home/ itself?', 4),
    ]
}
