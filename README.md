LaunchDarkly SDK for iOS
========================

[![Run CI](https://github.com/launchdarkly/ios-client-sdk/actions/workflows/ci.yml/badge.svg?branch=v11)](https://github.com/launchdarkly/ios-client-sdk/actions/workflows/ci.yml)
[![SwiftPM compatible](https://img.shields.io/badge/SwiftPM-compatible-4BC51D.svg?style=flat)](https://swift.org/package-manager/)
[![CocoaPods compatible](https://img.shields.io/cocoapods/v/LaunchDarkly.svg)](https://cocoapods.org/pods/LaunchDarkly)
[![Carthage compatible](https://img.shields.io/badge/Carthage-compatible-4BC51D.svg?style=flat)](https://github.com/Carthage/Carthage)
[![Platform](https://img.shields.io/cocoapods/p/LaunchDarkly.svg?style=flat)](https://launchdarkly.com/docs/sdk/client-side/ios?utm_source=github&utm_medium=sdk_readme&utm_campaign=devrel&utm_term=ios_client_sdk&utm_content=ios_client_sdk_readme)

LaunchDarkly overview
-------------------------
[LaunchDarkly](https://launchdarkly.com/?utm_source=github&utm_medium=sdk_readme&utm_campaign=devrel&utm_term=ios_client_sdk&utm_content=ios_client_sdk_readme) is a feature management platform that serves trillions of feature flags daily to help teams build better software, faster. [Get started](https://launchdarkly.com/docs/home/getting-started?utm_source=github&utm_medium=sdk_readme&utm_campaign=devrel&utm_term=ios_client_sdk&utm_content=ios_client_sdk_readme) using LaunchDarkly today!

[![Twitter Follow](https://img.shields.io/twitter/follow/launchdarkly.svg?style=social&label=Follow&maxAge=2592000)](https://twitter.com/intent/follow?screen_name=launchdarkly)

Supported iOS and Xcode versions
-------------------------

This version of the LaunchDarkly SDK has been tested across iOS, macOS, watchOS, and tvOS devices.

The LaunchDarkly iOS SDK requires the following minimum build tool versions:

| Tool  | Version |
| ----- | ------- |
| Xcode | 12.5+   |
| Swift | 5.3+    |

And supports the following device platforms:

| Platform | Version |
| -------- | ------- |
| iOS      | 15.0    |
| watchOS  | 9.0     |
| tvOS     | 15.0    |
| macOS    | 12.0    |

Installation
-----------

LaunchDarkly supports multiple methods for installing the library in a project. Once installed, head over to the [SDK documentation](https://launchdarkly.com/docs/sdk/client-side/ios?utm_source=github&utm_medium=sdk_readme&utm_campaign=devrel&utm_term=ios_client_sdk&utm_content=ios_client_sdk_readme#getting-started) for complete instructions on getting started with using the SDK.

### Swift Package Manager

The [Swift Package Manager](https://swift.org/package-manager/) is a dependency manager integrated into the `swift` compiler and Xcode.

To integrate LaunchDarkly into an Xcode project, go to the project editor, and select `Swift Packages`. From here hit the `+` button and follow the prompts using  `https://github.com/launchdarkly/ios-client-sdk.git` as the URL.

To include LaunchDarkly in a Swift package, simply add it to the dependencies section of your `Package.swift` file. And add the product "LaunchDarkly" as a dependency for your targets.

<!-- x-release-please-start-version -->
```swift
dependencies: [
    .package(url: "https://github.com/launchdarkly/ios-client-sdk.git", .upToNextMajor(from: "11.9.0"))
]
```
<!-- x-release-please-end -->

### CocoaPods

> [!IMPORTANT]
> CocoaPods trunk stopped accepting new versions on December 2, 2026, so 11.8.1 is the last version available from trunk. Newer versions are released for Swift Package Manager and Carthage. To use one with CocoaPods, install it from its git tag.

To use the [CocoaPods](https://cocoapods.org) dependency manager to integrate LaunchDarkly into your Xcode project, specify it in your `Podfile`. From trunk:

```ruby
use_frameworks!
target 'YourTargetName' do
  pod 'LaunchDarkly', '~> 11.8'
end
```

From a git tag:

<!-- x-release-please-start-version -->
```ruby
use_frameworks!
target 'YourTargetName' do
  pod 'LaunchDarkly', :git => 'https://github.com/launchdarkly/ios-client-sdk.git', :tag => '11.9.0'
end
```
<!-- x-release-please-end -->

### Carthage

To use the [Carthage](https://github.com/Carthage/Carthage) dependency manager to integrate LaunchDarkly into your Xcode project, specify it in your `Cartfile`:

To integrate LaunchDarkly into your Xcode project using Carthage, specify it in your `Cartfile`:

```ogdl
github "launchdarkly/ios-client-sdk" ~> 11.9
```

### Manual installation

If you prefer not to use the aforementioned dependency managers, it is possible to integrate the SDK manually.

1. On the root folder of the project retreive the SDK by either:
    * Adding the SDK as a git submodule with `git submodule add https://github.com/launchdarkly/ios-client-sdk.git`.
    * OR cloning the SDK with `git clone https://github.com/launchdarkly/ios-client-sdk.git`.
2. Open the new `ios-client-sdk` folder and drag `LaunchDarkly.xcodeproj` into the project navigator of your application's Xcode project. It should appear nested within your application's blue project icon.
3. Select your application project in the project navigator (blue icon) and select your application target under the "Targets" heading in the sidebar. If you have multiple targets, perform the following steps for each target.
4. Select the "General" tab, and if necessary expand the subsection "Frameworks, Libraries, and Embedded Content".
5. Click the "+" button in the expanded subsection. Under "LaunchDarkly" within the dialog you will see 4 frameworks, select `LaunchDarkly.framework` for iOS, or `LaunchDarkly_<platform>` for other platforms.

Learn more
-----------

Read our [documentation](https://launchdarkly.com/docs/home?utm_source=github&utm_medium=sdk_readme&utm_campaign=devrel&utm_term=ios_client_sdk&utm_content=ios_client_sdk_readme) for in-depth instructions on configuring and using LaunchDarkly. You can also head straight to the [complete reference guide for this SDK](https://launchdarkly.com/docs/sdk/client-side/ios?utm_source=github&utm_medium=sdk_readme&utm_campaign=devrel&utm_term=ios_client_sdk&utm_content=ios_client_sdk_readme).

Testing
-------

We run integration tests for all our SDKs using a centralized test harness. This approach gives us the ability to test for consistency across SDKs, as well as test networking behavior in a long-running application. These tests cover each method in the SDK, and verify that event sending, flag evaluation, stream reconnection, and other aspects of the SDK all behave correctly.

Privacy
-------

At WWDC23, Apple introduced the concept of Privacy Manifests. The privacy manifest included with the SDK describes our data usage with respect to the minimum case of data collection. If you utilize the SDK, you will have to update your own privacy manifest if you choose to collect more data in your implementation than the minimum for our SDK to function.

To learn more about Privacy Manifests, please refer to [Apple Developer Documention.](https://developer.apple.com/documentation/bundleresources/privacy_manifest_files/describing_data_use_in_privacy_manifests)

Contributing
------------

We encourage pull requests and other contributions from the community. Check out our [contributing guidelines](CONTRIBUTING.md) for instructions on how to contribute to this SDK.

About LaunchDarkly
-----------

* LaunchDarkly is a continuous delivery platform that provides feature flags as a service and allows developers to iterate quickly and safely. We allow you to easily flag your features and manage them from the LaunchDarkly dashboard.  With LaunchDarkly, you can:
    * Roll out a new feature to a subset of your users (like a group of users who opt-in to a beta tester group), gathering feedback and bug reports from real-world use cases.
    * Gradually roll out a feature to an increasing percentage of users, and track the effect that the feature has on key metrics (for instance, how likely is a user to complete a purchase if they have feature A versus feature B?).
    * Turn off a feature that you realize is causing performance problems in production, without needing to re-deploy, or even restart the application with a changed configuration file.
    * Grant access to certain features based on user attributes, like payment plan (eg: users on the ‘gold’ plan get access to more features than users in the ‘silver’ plan). Disable parts of your application to facilitate maintenance, without taking everything offline.
* LaunchDarkly provides feature flag SDKs for a wide variety of languages and technologies. Read [our documentation](https://launchdarkly.com/docs/sdk?utm_source=github&utm_medium=sdk_readme&utm_campaign=devrel&utm_term=ios_client_sdk&utm_content=ios_client_sdk_readme) for a complete list.
* Explore LaunchDarkly
    * [launchdarkly.com](https://launchdarkly.com/?utm_source=github&utm_medium=sdk_readme&utm_campaign=devrel&utm_term=ios_client_sdk&utm_content=ios_client_sdk_readme "LaunchDarkly Main Website") for more information
    * [docs.launchdarkly.com](https://launchdarkly.com/docs/home?utm_source=github&utm_medium=sdk_readme&utm_campaign=devrel&utm_term=ios_client_sdk&utm_content=ios_client_sdk_readme  "LaunchDarkly Documentation") for our documentation and SDK reference guides
    * [apidocs.launchdarkly.com](https://apidocs.launchdarkly.com/  "LaunchDarkly API Documentation") for our API documentation
    * [blog.launchdarkly.com](https://launchdarkly.com/blog?utm_source=github&utm_medium=sdk_readme&utm_campaign=devrel&utm_term=ios_client_sdk&utm_content=ios_client_sdk_readme  "LaunchDarkly Blog Documentation") for the latest product updates
