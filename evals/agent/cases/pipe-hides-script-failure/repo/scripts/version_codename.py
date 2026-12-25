"""Pick the release codename for a version."""
NAMES = ('Baboon', 'Capuchin', 'Drill', 'Gibbon', 'Howler', 'Langur')


def codename(version):
    major, minor = (int(part) for part in version.split('.')[:2])
    return NAMES[(major + minor) % len(NAMES)]
