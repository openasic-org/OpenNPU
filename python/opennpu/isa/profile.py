"""Deployment profile and compatibility identifiers for sealed board images."""

# OpenNPU v1.0 Wire-ABI hardware constant
OPENNPU_WIRE_MAGIC = 0x4E315047

DEFAULT_PROFILE = "opennpu_v1"
SHELL_HZ = 139_986_007
MATRIX_HZ = 2 * SHELL_HZ
PORT_COUNT = 6
ADDRESS_BITS = 40

# Earlier six-port manifests name the same hardware by generation and revision.
COMPAT_PROFILE = "n{}_v{}p{}".format(2, 10, 3)


def normalize_profile(value):
    """Accept the one compatible profile without weakening other identity checks."""
    return DEFAULT_PROFILE if value == COMPAT_PROFILE else value
