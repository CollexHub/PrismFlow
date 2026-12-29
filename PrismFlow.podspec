Pod::Spec.new do |spec|
  spec.name = 'PrismFlow'
  spec.version = '1.0.0'
  spec.summary = 'Swift and Metal image and video frame processing framework.'
  spec.homepage = 'https://github.com/CollexHub/PrismFlow'
  spec.author = 'maojiu'
  spec.license = {
    :type => 'Unspecified',
    :text => 'The repository does not declare a license.'
  }
  spec.source = {
    :git => 'https://github.com/CollexHub/PrismFlow.git',
    :branch => 'main'
  }

  spec.cocoapods_version = '>= 1.13.0'
  spec.swift_version = '5.0'
  spec.ios.deployment_target = '27.0'
  spec.osx.deployment_target = '27.0'
  spec.visionos.deployment_target = '27.0'

  spec.source_files = 'PrismFlow/**/*.{swift,metal}'
  spec.frameworks = 'Metal'
end
