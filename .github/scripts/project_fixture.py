"""A small XcodeGen project with the release shape of both apps, for the release path tests.

The tests build on this fixture instead of the repository's project.yml, so a later change of the real project,
such as a new extension target, does not change what a test proves.
"""

APP = 'at.oncloud.encryptedmemories'
WIDGET = APP + '.widget'
WIDGET_TARGET = 'EncryptedMemoriesMobileWidget'

SHIPPING = """settings:
  base:
    ENCRYPTED_MEMORIES_PROVISIONING_PROFILE_SPECIFIER: ""
targets:
  EncryptedMemories:
    type: application
    deploymentTarget: "30.0"
    platform: macOS
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: at.oncloud.encryptedmemories
        CODE_SIGN_ENTITLEMENTS: App/EncryptedMemories.entitlements
      configs:
        Release:
          PROVISIONING_PROFILE_SPECIFIER: $(ENCRYPTED_MEMORIES_PROVISIONING_PROFILE_SPECIFIER)
  EncryptedMemoriesMobile:
    type: application
    deploymentTarget: "30.0"
    platform: iOS
    dependencies:
      - package: EncryptedMemoriesKit
        product: PhotosCore
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: at.oncloud.encryptedmemories
        PRODUCT_NAME: EncryptedMemoriesMobile
      configs:
        Release:
          PROVISIONING_PROFILE_SPECIFIER: $(ENCRYPTED_MEMORIES_PROVISIONING_PROFILE_SPECIFIER)
schemes:
  EncryptedMemoriesMobile:
    build:
      targets:
        EncryptedMemoriesMobile: all
"""

WIDGET_BLOCK = """  EncryptedMemoriesMobileWidget:
    type: app-extension
    platform: iOS
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: at.oncloud.encryptedmemories.widget
      configs:
        Release:
          PROVISIONING_PROFILE_SPECIFIER: $(ENCRYPTED_MEMORIES_WIDGET_PROVISIONING_PROFILE_SPECIFIER)
"""


def with_widget(text=SHIPPING):
    """The fixture with an iOS widget extension that the iOS app embeds."""
    dependency = '    dependencies:\n      - package: EncryptedMemoriesKit\n'
    assert text.count(dependency) == 1 and text.count('schemes:\n') == 1
    text = text.replace(dependency, '    dependencies:\n      - target: EncryptedMemoriesMobileWidget\n'
                        '      - package: EncryptedMemoriesKit\n')
    return text.replace('schemes:\n', WIDGET_BLOCK + 'schemes:\n')
