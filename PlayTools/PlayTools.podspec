#
# Be sure to run `pod lib lint GoChannel.podspec' to ensure this is a
# valid spec before submitting.
#
# Any lines starting with a # are optional, but their use is encouraged
# To learn more about a Podspec see https://guides.cocoapods.org/syntax/podspec.html
#

Pod::Spec.new do |s|
    s.name             = 'PlayTools'
    s.version          = '1.3.0-rc4'
    s.summary          = 'PlayTools from PlayCover'
    s.swift_versions   = '6'
  # This description is used to generate tags and improve search results.
  #   * Think: What does it do? Why did you write it? What is the focus?
  #   * Try to keep it short, snappy and to the point.
  #   * Write the description between the DESC delimiters below.
  #   * Finally, don't worry about the indent, CocoaPods strips it!
  
    s.description      = <<-DESC
  MacOver runtime compatibility framework (PlayTools) enabling iOS/iPadOS applications on Apple Silicon Macs with viewport, input, and system integration.
                         DESC
  
    s.homepage         = 'https://github.com/MakeDieOrz/MacOver'
    # s.screenshots     = 'www.example.com/screenshots_1', 'www.example.com/screenshots_2'
    s.license          = { :type => 'AGPLv3', :file => 'LICENSE' }
    s.author           = { 'MacOver Maintainers' => 'maintainers@makedie.app' }
    s.source           = { :git => 'https://github.com/MakeDieOrz/MacOver.git', :tag => "v#{s.version}" }
    # s.social_media_url = 'https://twitter.com/<TWITTER_USERNAME>'
  
    s.platforms = { :osx => '26.0', :ios => '26.0' }
    s.source_files = 'PlayTools/**/*.{h,m,c,swift}'
  
    # s.resource_bundles = {
    #   'GoChannel' => ['GoChannel/Assets/*.png']
    # }
    s.ios.framework  = 'UIKit', 'IOKit'
    s.exclude_files = "PlayTools/Info.plist"
    s.public_header_files = 'PlayTools/PlayTools.h'
    s.pod_target_xcconfig = { 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'x86_64' }
    s.user_target_xcconfig = { 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'x86_64' }
    # s.frameworks = 'Cocoa'
    # s.dependency 'AFNetworking', '~> 2.3'
end