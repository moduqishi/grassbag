Pod::Spec.new do |s|
  s.name             = 'GrassBagIosContainer'
  s.version          = '1.0.0'
  s.summary          = 'GrassBag iOS Dual-Layer Local DSH Container (NodeMobile 24 + iSH-ARM64 Alpine)'
  s.description      = 'Runs @deepseek-ai/dsh and dsh-gbridge natively via NodeMobile 24 while executing POSIX shells, apk, and CLI tools inside an embedded iSH-ARM64 Alpine Linux fakefs container.'
  s.homepage         = 'https://github.com/moduqishi/grassbag'
  s.license          = { :type => 'GPL-3.0-or-later', :file => '../../../../runtime/THIRD_PARTY_ISH_NOTICE.md' }
  s.author           = { 'GrassBag' => 'noreply@grassbag.dev' }
  s.source           = { :path => '.' }

  s.ios.deployment_target = '15.0'
  s.swift_version = '5.0'
  s.static_framework = true

  s.source_files = 'Sources/**/*.{h,m,swift}'
  s.public_header_files = 'Sources/include/*.h'
  s.preserve_paths = 'Vendor/**/*', 'Resources/**/*'

  resource_bundles = {}
  if Dir.exist?(File.join(__dir__, 'Resources', 'runtime'))
    resource_bundles['GrassBagIosRuntime'] = ['Resources/runtime']
  end
  if Dir.exist?(File.join(__dir__, 'Resources', 'python-stdlib'))
    resource_bundles['GrassBagIosPython'] = ['Resources/python-stdlib']
  end
  s.resource_bundles = resource_bundles unless resource_bundles.empty?

  xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386 x86_64',
    'CLANG_ALLOW_NON_MODULAR_INCLUDES_IN_FRAMEWORK_MODULES' => 'YES',
  }

  preprocessor_defs = ['$(inherited)']
  other_ldflags = ['$(inherited)', '-lz', '-lresolv', '-lsqlite3']

  vendored_frameworks = []
  nodemobile_xc = File.join(__dir__, 'Vendor', 'NodeMobile.xcframework')
  if Dir.exist?(nodemobile_xc)
    vendored_frameworks << 'Vendor/NodeMobile.xcframework'
    preprocessor_defs << 'GRASSBAG_HAS_NODEMOBILE=1'
    # Do NOT link NodeMobile eagerly (even via -weak_framework): GbNodeMobileBridge loads it
    # lazily via dlopen() after verifying iOS >= 17, preventing dyld minos 17.0 crashes on iOS 15/16
    # and avoiding 246 C++ static initializers of the 61 MB framework before main() on every launch.
  end

  python_xc = File.join(__dir__, 'Vendor', 'Python.xcframework')
  if Dir.exist?(python_xc)
    vendored_frameworks << 'Vendor/Python.xcframework'
    preprocessor_defs << 'GRASSBAG_HAS_PYTHON=1'
    # Do NOT link Python eagerly (even via -weak_framework): GbPythonBridge loads it lazily via
    # dlopen() on first python/python3 invocation, keeping cold launch overhead at zero.
  end

  s.vendored_frameworks = vendored_frameworks unless vendored_frameworks.empty?

  ish_device_lib = File.join(__dir__, 'Vendor', 'ish', 'libs', 'iphoneos', 'libish.a')
  ish_sim_lib = File.join(__dir__, 'Vendor', 'ish', 'libs', 'iphonesimulator', 'libish.a')
  if File.exist?(ish_device_lib) && File.exist?(ish_sim_lib)
    preprocessor_defs << 'GRASSBAG_HAS_ISH=1'
    preprocessor_defs << 'ENGINE_ASBESTOS=1'
    preprocessor_defs << 'GUEST_ARM64=1'
    preprocessor_defs << 'KERNEL_ISH=1'
    xcconfig['HEADER_SEARCH_PATHS'] = '$(inherited) "$(PODS_TARGET_SRCROOT)/Vendor/ish/include" "$(PODS_TARGET_SRCROOT)/Vendor/ish/include/ish"'
    xcconfig['LIBRARY_SEARCH_PATHS[sdk=iphoneos*]'] = '$(inherited) "$(PODS_TARGET_SRCROOT)/Vendor/ish/libs/iphoneos"'
    xcconfig['LIBRARY_SEARCH_PATHS[sdk=iphonesimulator*]'] = '$(inherited) "$(PODS_TARGET_SRCROOT)/Vendor/ish/libs/iphonesimulator"'
    other_ldflags << '-lish' << '-lish_emu' << '-lfakefs'
  end

  xcconfig['GCC_PREPROCESSOR_DEFINITIONS'] = preprocessor_defs.join(' ')
  xcconfig['OTHER_LDFLAGS'] = other_ldflags.join(' ')
  s.pod_target_xcconfig = xcconfig
  user_xcconfig = {
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386 x86_64',
    'OTHER_LDFLAGS' => other_ldflags.join(' '),
  }
  if File.exist?(ish_device_lib) && File.exist?(ish_sim_lib)
    user_xcconfig['LIBRARY_SEARCH_PATHS[sdk=iphoneos*]'] = '$(inherited) "${PODS_ROOT}/../LocalPackages/GrassBagIosContainer/Vendor/ish/libs/iphoneos"'
    user_xcconfig['LIBRARY_SEARCH_PATHS[sdk=iphonesimulator*]'] = '$(inherited) "${PODS_ROOT}/../LocalPackages/GrassBagIosContainer/Vendor/ish/libs/iphonesimulator"'
  end
  s.user_target_xcconfig = user_xcconfig
  s.libraries = 'z', 'resolv', 'sqlite3'
end
