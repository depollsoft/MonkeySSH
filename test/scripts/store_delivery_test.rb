# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../../scripts/store_metadata'
require_relative '../../scripts/testflight_delivery'

class StoreDeliveryTest < Minitest::Test
  Version = Struct.new(:version_string, :app_version_state)
  App = Struct.new(:version) do
    def get_edit_app_store_version(platform:)
      raise 'wrong platform' unless platform == 'IOS'

      version
    end
  end

  def test_editable_version_is_selected_without_mutating_the_store
    assert_equal '1.2.3', StoreMetadata.editable_version!(App.new(Version.new('1.2.3', 'PREPARE_FOR_SUBMISSION')))
  end

  def test_missing_or_locked_version_fails_immediately
    [nil, App.new(nil), App.new(Version.new('1.2.3', 'WAITING_FOR_REVIEW')),
     App.new(Version.new('1.2.3', 'READY_FOR_DISTRIBUTION'))].each do |app|
      assert_raises(RuntimeError) { StoreMetadata.editable_version!(app) }
    end
  end

  def test_requested_version_must_match
    app = App.new(Version.new('1.2.3', 'PREPARE_FOR_SUBMISSION'))
    assert_equal '1.2.3', StoreMetadata.editable_version!(app, requested_version: '1.2.3')
    assert_raises(RuntimeError) { StoreMetadata.editable_version!(app, requested_version: '1.2.4') }
  end

  def test_copy_only_sync_preserves_existing_media
    assert StoreMetadata.include_media?({})
    assert StoreMetadata.include_media?(skip_media: false)
    refute StoreMetadata.include_media?(skip_media: true)
    refute StoreMetadata.include_media?(skip_media: 'true')
  end

  def test_followup_round_trip_preserves_notes_and_checks_exact_build_identity
    data = TestflightDelivery.metadata(app_identifier: 'app.private', version: '1.2.3',
                                      build_number: 123, changelog: 'Changes',
                                      localized_build_info: {'en-US': {whats_new: 'New stuff'}})
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'metadata.json')
      File.write(path, JSON.generate(data))
      expected = {app_identifier: 'app.private', version: '1.2.3', build_number: '123'}
      assert_equal data, TestflightDelivery.read(path, **expected)
      [{app_identifier: 'app.production'}, {version: '1.2.4'}, {build_number: '124'}].each do |change|
        assert_raises(RuntimeError) { TestflightDelivery.read(path, **expected.merge(change)) }
      end
    end
  end

  def test_upload_never_waits_for_notes_or_submits_for_review
    options = TestflightDelivery.upload_options
    assert options[:skip_waiting_for_build_processing]
    assert options[:skip_submission]
    refute options[:distribute_external]
    assert_nil options[:changelog]
    assert_nil options[:localized_build_info]
  end

  def test_invalid_version_metadata_is_rejected
    [{version: ''}, {version: 'garbage'}, {build_number: '0'}, {build_number: '../123'}].each do |invalid|
      assert_raises(RuntimeError) do
        TestflightDelivery.metadata(**{app_identifier: 'app.private', version: '1.2.3',
                                      build_number: '123', changelog: '', localized_build_info: {}}.merge(invalid))
      end
    end
  end
end

# Evaluate the real Fastfile with only its external actions replaced. This
# checks the lane handoff and match options without credentials or Xcode.
class FastfileHarness
  attr_reader :lanes, :calls

  def initialize(preserve_metadata_lane: false)
    @lanes = {}
    @calls = []
    file = File.expand_path('../../ios/fastlane/Fastfile', __dir__)
    instance_eval(File.read(file), file)
    @lanes[:get_api_key] = proc { {} }
    @lanes[:check_match_persistence] = proc {}
    @lanes[:testflight_release_notes] = proc { ['Changes', {'en-US': {whats_new: 'Changes'}}] }
    @lanes[:resolved_ipa_path] = proc { |options| options.fetch(:ipa_path) }
    @lanes[:sync_metadata] = proc { |options| @calls << [:sync_metadata, options] } unless preserve_metadata_lane
  end

  def default_platform(*) = nil
  def desc(*) = nil
  def before_all(*) = nil
  def platform(*) = yield
  def lane(name, &block) = @lanes[name] = block
  alias private_lane lane

  def method_missing(name, *args)
    return instance_exec(*args, &@lanes.fetch(name)) if @lanes.key?(name)
    return @calls << [name, args.first] if %i[pilot match deliver update_code_signing_settings build_app].include?(name)

    super
  end

  def respond_to_missing?(name, *) = @lanes.key?(name) || super
end

class FastfileDeliveryTest < Minitest::Test
  def setup
    @harness = FastfileHarness.new
    @env = ENV.to_h
  end

  def teardown
    ENV.replace(@env)
  end

  def test_a_screenshot_the_store_refused_is_retried_before_the_job_times_out
    ENV.delete('SPACESHIP_SCREENSHOT_UPLOAD_TIMEOUT')
    FastfileHarness.new
    assert_equal '1', ENV.fetch('SPACESHIP_SCREENSHOT_UPLOAD_TIMEOUT')
  end

  def test_metadata_upload_discovers_previews_from_fastlanes_working_directory
    harness = FastfileHarness.new(preserve_metadata_lane: true)
    harness.lanes[:check_metadata_editable] = proc { '1.2.3' }
    %i[patch_app_store_ready_for_review_lookup patch_deliver_review_attachment_fetch
       patch_deliver_review_information_sync].each do |lane|
      harness.lanes[lane] = proc {}
    end
    fastlane_dir = File.expand_path('../../ios/fastlane', __dir__)
    previews_dir = File.join(fastlane_dir, 'app-previews')
    existed = Dir.exist?(previews_dir)
    FileUtils.mkdir_p(previews_dir)
    Dir.mktmpdir('preview-test-', previews_dir) do |locale_dir|
      File.write(File.join(locale_dir, 'iphone_67_1.mov'), 'test preview')
      Dir.chdir(fastlane_dir) { harness.sync_metadata(app_version: '1.2.3') }
      options = harness.calls.assoc(:deliver).last
      assert_equal previews_dir, options[:app_previews_path]
      assert options[:overwrite_preview_videos]
      assert_equal 4, options[:version_check_wait_retry_limit]
    end
  ensure
    Dir.rmdir(previews_dir) if previews_dir && !existed && Dir.exist?(previews_dir)
  end

  def test_ready_for_review_lookup_patch_includes_ready_for_review_app_info
    @harness.patch_app_store_ready_for_review_lookup

    ready_info = Struct.new(:state).new('READY_FOR_REVIEW')
    live_info = Struct.new(:state).new('READY_FOR_DISTRIBUTION')
    editable_info = Struct.new(:state).new('PREPARE_FOR_SUBMISSION')

    client_with = Struct.new(:models) do
      def get_app_infos(app_id:, includes:)
        Struct.new(:to_models).new(models)
      end
    end

    app = Spaceship::ConnectAPI::App.new('app-id', nil)
    assert_equal ready_info, app.fetch_edit_app_info(client: client_with.new([live_info, ready_info]))

    app_with_editable = Spaceship::ConnectAPI::App.new('app-id', editable_info)
    assert_equal editable_info, app_with_editable.fetch_edit_app_info(client: client_with.new([live_info]))

    assert_nil app.fetch_edit_app_info(client: client_with.new([live_info]))
  end

  def test_ci_beta_upload_passes_notes_to_followup_instead_of_waiting_on_mac
    Dir.mktmpdir do |dir|
      ENV['FLUTTY_TESTFLIGHT_METADATA_PATH'] = File.join(dir, 'followup.json')
      ENV['FLUTTY_BUILD_NAME'] = '1.2.3'
      ENV['BUILD_NUMBER'] = '123'
      @harness.beta(scheme: 'Private', ipa_path: '/tmp/test.ipa', skip_metadata: true)
      data = JSON.parse(File.read(ENV.fetch('FLUTTY_TESTFLIGHT_METADATA_PATH')))
      assert_equal 'xyz.depollsoft.monkeyssh.private', data['app_identifier']
      assert_equal 'Changes', data['changelog']
      assert_equal 'Changes', data.dig('localized_build_info', 'en-US', 'whats_new')
      pilot = @harness.calls.assoc(:pilot).last
      assert pilot[:skip_waiting_for_build_processing]
      assert_nil pilot[:changelog]
      assert_nil pilot[:localized_build_info]
      refute @harness.calls.assoc(:sync_metadata)
    end
  end

  def test_ci_beta_preserves_explicit_metadata_sync
    Dir.mktmpdir do |dir|
      ENV['FLUTTY_TESTFLIGHT_METADATA_PATH'] = File.join(dir, 'followup.json')
      ENV['FLUTTY_BUILD_NAME'] = '1.2.3'
      ENV['BUILD_NUMBER'] = '123'
      @harness.beta(scheme: 'Private', ipa_path: '/tmp/test.ipa', skip_metadata: false)
      assert_equal '1.2.3', @harness.calls.assoc(:sync_metadata).last[:app_version]
    end
  end

  def test_local_beta_still_waits_and_sets_notes
    ENV.delete('FLUTTY_TESTFLIGHT_METADATA_PATH')
    @harness.beta(scheme: 'Private', ipa_path: '/tmp/test.ipa', skip_metadata: true)
    pilot = @harness.calls.assoc(:pilot).last
    refute pilot[:skip_waiting_for_build_processing]
    assert_equal 'Changes', pilot[:changelog]
  end

  def test_readonly_adhoc_signing_never_requests_profile_regeneration
    @harness.sync_certs(app_identifier: ['app', 'app.extension'], type: 'adhoc', readonly: true)
    options = @harness.calls.assoc(:match).last
    assert options[:readonly]
    refute options[:force_for_new_devices]
  end

  def test_trusted_adhoc_writer_can_refresh_devices
    @harness.sync_certs(app_identifier: ['app', 'app.extension'], type: 'adhoc', readonly: false)
    assert @harness.calls.assoc(:match).last[:force_for_new_devices]
  end

  def test_only_writable_signing_receives_the_repository_write_credential
    ENV['MATCH_GIT_WRITE_BASIC_AUTHORIZATION'] = 'test-write-authorization'
    @harness.sync_certs(app_identifier: ['app'], type: 'adhoc', readonly: false)
    options = @harness.calls.assoc(:match).last
    assert_equal 'test-write-authorization', options[:git_basic_authorization]

    @harness.calls.clear
    @harness.sync_certs(app_identifier: ['app'], type: 'adhoc', readonly: true)
    options = @harness.calls.assoc(:match).last
    refute options.key?(:git_basic_authorization)
  end

  def test_monkeymux_uses_only_the_existing_developer_id_application_identity
    @harness.setup_monkeymux_signing
    assert_equal [[:match, {type: 'developer_id', platform: 'macos', team_id: '43AWMS3YJX',
                            readonly: true, skip_provisioning_profiles: true}]], @harness.calls
  end

  def test_profile_regeneration_registers_and_signs_every_extension
    registered = []
    @harness.lanes[:ensure_bundle_ids] = proc { |options| registered << options[:identifiers] }
    @harness.regenerate_profiles(scheme: 'Private')
    expected = %w[
      xyz.depollsoft.monkeyssh.private
      xyz.depollsoft.monkeyssh.private.ConnectionStatusLiveActivity
      xyz.depollsoft.monkeyssh.private.NotificationService
      xyz.depollsoft.monkeyssh.private.Share
    ]
    assert_equal [expected], registered
    options = @harness.calls.assoc(:match).last
    assert_equal expected, options[:app_identifier]
    assert options[:force]
    refute options[:readonly]
  end

  def test_archive_signs_each_extension_with_its_own_profile
    @harness.build_and_sign(scheme: 'Production')
    assert_equal %w[
      xyz.depollsoft.monkeyssh
      xyz.depollsoft.monkeyssh.ConnectionStatusLiveActivity
      xyz.depollsoft.monkeyssh.NotificationService
      xyz.depollsoft.monkeyssh.Share
    ], @harness.calls.assoc(:match).last[:app_identifier]
    signing = @harness.calls.select { |name, _| name == :update_code_signing_settings }.map(&:last)
    assert_equal(
      {
        'Runner' => 'match AppStore xyz.depollsoft.monkeyssh',
        'ConnectionStatusLiveActivityExtension' => 'match AppStore xyz.depollsoft.monkeyssh.ConnectionStatusLiveActivity',
        'ShareExtension' => 'match AppStore xyz.depollsoft.monkeyssh.Share',
        'NotificationServiceExtension' => 'match AppStore xyz.depollsoft.monkeyssh.NotificationService',
      },
      signing.to_h { |options| [options[:targets].first, options[:profile_name]] },
    )
    assert(signing.all? { |options| options[:build_configurations] == ['Release-Production'] })
  end

  def test_unknown_scheme_is_refused_before_signing
    assert_raises(RuntimeError) { @harness.signing_app_ids(scheme: 'Staging') }
  end

  def test_share_resigning_requires_the_matching_group_on_both_profiles
    %w[app.production app.private].each do |app_id|
      group = "group.#{app_id}.share"
      profiles = { 'runner' => [group], 'share' => [group] }
      @harness.lanes[:profile_app_groups] = proc { |options| profiles.fetch(options.fetch(:entitlements_path)) }
      validate = lambda do
        @harness.verify_share_profiles(app_identifier: app_id, runner_path: 'runner', share_path: 'share')
      end
      validate.call
      profiles.keys.each do |path|
        [nil, [], ['group.wrong.share'], group, [group, 'group.other.share']].each do |invalid|
          profiles[path] = invalid
          error = assert_raises(RuntimeError) { validate.call }
          assert_includes error.message, path.capitalize
          assert_includes error.message, group
          assert_includes error.message, 'Regenerate iOS Provisioning Profiles'
        end
        profiles[path] = [group]
      end
    end
  end

  def test_resigned_app_keeps_the_profiles_keychain_groups_first
    # The first group is where keychain items written without one live, and
    # re-signed builds have always used the profile's list, so it must not move.
    groups = @harness.resign_keychain_groups(
      profile_groups: ['43AWMS3YJX.*', 'com.apple.token'],
      push_group: '43AWMS3YJX.xyz.depollsoft.monkeyssh.private.push',
      keep_profile_groups: true,
    )
    assert_equal ['43AWMS3YJX.*', 'com.apple.token', '43AWMS3YJX.xyz.depollsoft.monkeyssh.private.push'], groups
  end

  def test_resigned_notification_service_gets_only_the_push_group
    groups = @harness.resign_keychain_groups(
      profile_groups: ['43AWMS3YJX.*', 'com.apple.token'],
      push_group: '43AWMS3YJX.xyz.depollsoft.monkeyssh.private.push',
      keep_profile_groups: false,
    )
    assert_equal ['43AWMS3YJX.xyz.depollsoft.monkeyssh.private.push'], groups
  end

  def test_push_keychain_group_uses_the_profiles_app_id_prefix
    assert_equal '43AWMS3YJX.xyz.depollsoft.monkeyssh.push', @harness.push_keychain_group(
      app_identifier: 'xyz.depollsoft.monkeyssh',
      application_identifier: '43AWMS3YJX.xyz.depollsoft.monkeyssh',
    )
    ['43AWMS3YJX.xyz.depollsoft.monkeyssh.private', 'xyz.depollsoft.monkeyssh', nil].each do |identifier|
      assert_raises(RuntimeError) do
        @harness.push_keychain_group(app_identifier: 'xyz.depollsoft.monkeyssh', application_identifier: identifier)
      end
    end
  end

  def test_followup_waits_for_and_updates_only_the_requested_build
    with_followup do |path|
      processed = Struct.new(:app_version, :version).new('1.2.3', '123')
      watcher = lambda do |**options|
        assert_equal 'app-id', options[:app_id]
        assert_equal '1.2.3', options[:app_version]
        assert_equal '123', options[:build_version]
        assert_equal 1200, options[:timeout_duration]
        refute options[:select_latest]
        refute options[:return_spaceship_testflight_build]
        assert options[:wait_for_build_beta_detail_processing]
        processed
      end
      with_stub(FastlaneCore::BuildWatcher, :wait_for_build_processing_to_be_complete, watcher) do
        @harness.finish_testflight(scheme: 'Private', metadata_path: path)
      end
      pilot = @harness.calls.assoc(:pilot).last
      assert pilot[:distribute_only]
      assert_equal 'ios', pilot[:app_platform]
      refute pilot[:distribute_external]
      assert_equal '123', pilot[:build_number]
      assert_equal 'Changes', pilot[:changelog]
    end
  end

  def test_followup_accepts_apples_normalized_marketing_version
    with_followup(version: '1.2.0') do |path|
      processed = Struct.new(:app_version, :version).new('1.2', '123')
      with_stub(FastlaneCore::BuildWatcher, :wait_for_build_processing_to_be_complete, processed) do
        @harness.finish_testflight(scheme: 'Private', metadata_path: path)
      end
      pilot = @harness.calls.assoc(:pilot).last
      assert_equal '1.2', pilot[:app_version]
      assert_equal '123', pilot[:build_number]
    end
  end

  def test_followup_rejects_a_different_processed_build
    with_followup do |path|
      processed = Struct.new(:app_version, :version).new('1.2.3', '124')
      with_stub(FastlaneCore::BuildWatcher, :wait_for_build_processing_to_be_complete, processed) do
        assert_raises(RuntimeError) { @harness.finish_testflight(scheme: 'Private', metadata_path: path) }
      end
      refute @harness.calls.assoc(:pilot)
    end
  end

  private

  def with_stub(object, name, value)
    original = object.method(name)
    replacement = value.is_a?(Proc) ? value : proc { |*| value }
    object.define_singleton_method(name) { |*args, **kwargs| replacement.call(*args, **kwargs) }
    yield
  ensure
    object.define_singleton_method(name, original)
  end

  def with_followup(version: '1.2.3')
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'metadata.json')
      ENV['FLUTTY_BUILD_NAME'] = version
      ENV['BUILD_NUMBER'] = '123'
      File.write(path, JSON.generate(TestflightDelivery.metadata(
        app_identifier: 'xyz.depollsoft.monkeyssh.private', version: version,
        build_number: '123', changelog: 'Changes', localized_build_info: {},
      )))
      with_stub(Spaceship::ConnectAPI::App, :find, Struct.new(:id).new('app-id')) { yield path }
    end
  end
end

# External API boundaries only. Lane code above is loaded from the Fastfile.
module Spaceship
  module ConnectAPI
    module Platform
      IOS = 'IOS'
      MAC_OS = 'MAC_OS'
    end

    class AppStoreVersion
      ESSENTIAL_INCLUDES = 'appStoreVersionLocalizations'
      module AppVersionState
        READY_FOR_REVIEW = 'READY_FOR_REVIEW'
      end
    end

    class AppInfo
      ESSENTIAL_INCLUDES = 'primaryCategory'
      module State
        READY_FOR_REVIEW = 'READY_FOR_REVIEW'
      end
    end

    class BundleId
      def self.find(*) = raise('BundleId API must be stubbed')
    end

    def self.post_app_store_version(**) = raise('post_app_store_version must be stubbed')

    class App
      attr_reader :id

      def initialize(id = 'app-id', original_app_info = nil)
        @id = id
        @original_app_info = original_app_info
      end

      def self.find(*) = raise('App Store API must be stubbed')

      def get_edit_app_store_version(client: nil, platform: nil, includes: nil) = nil

      def get_app_store_versions(filter: nil, includes: nil) = []

      def fetch_edit_app_info(client: nil, includes: nil) = @original_app_info
    end
  end
end
$LOADED_FEATURES << 'spaceship/connect_api/models/app.rb'

module FastlaneCore
  class BuildWatcher
    def self.wait_for_build_processing_to_be_complete(**) = raise('Build polling must be stubbed')
  end
end
$LOADED_FEATURES << 'fastlane_core/build_watcher.rb'

module UI
  def self.user_error!(message) = raise(message)
  def self.important(*) = nil
end

class MacosFastfileHarness
  attr_reader :lanes, :calls

  def initialize
    @lanes = {}
    @calls = []
    file = File.expand_path('../../macos/fastlane/Fastfile', __dir__)
    instance_eval(File.read(file), file)
    @lanes[:get_api_key] = proc { {} }
    @lanes[:check_match_persistence] = proc {}
    @lanes[:resolved_pkg_path] = proc { |options| options.fetch(:pkg_path) }
  end

  def default_platform(*) = nil
  def desc(*) = nil
  def before_all(*) = nil
  def platform(*) = yield
  def lane(name, &block) = @lanes[name] = block
  alias private_lane lane

  def method_missing(name, *args)
    return instance_exec(*args, &@lanes.fetch(name)) if @lanes.key?(name)
    return @calls << [name, args.first] if %i[pilot match deliver update_code_signing_settings build_mac_app].include?(name)

    super
  end

  def respond_to_missing?(name, *) = @lanes.key?(name) || super
end

class MacosFastfileDeliveryTest < Minitest::Test
  def setup
    @env = ENV.to_h
    @harness = MacosFastfileHarness.new
    # A checkout can have the pages, which are not in git.
    @glob = Dir.method(:glob)
    restored_pages
  end

  def teardown
    ENV.replace(@env)
    Dir.define_singleton_method(:glob, @glob)
  end

  def restored_pages(*pages)
    Dir.define_singleton_method(:glob) do |pattern, *|
      raise pattern unless pattern.end_with?('/macos/fastlane/screenshots/*/*.png')

      pages
    end
  end

  def test_a_screenshot_the_store_refused_is_retried_before_the_job_times_out
    ENV.delete('SPACESHIP_SCREENSHOT_UPLOAD_TIMEOUT')
    MacosFastfileHarness.new
    assert_equal '1', ENV.fetch('SPACESHIP_SCREENSHOT_UPLOAD_TIMEOUT')
  end

  def test_build_pkg_signs_for_mac_app_store_with_display_name_override
    @harness.build_pkg(scheme: 'Private')
    match_call = @harness.calls.find { |name, _| name == :match }.last
    assert_equal 'macos', match_call[:platform]
    assert_equal 'appstore', match_call[:type]
    assert_equal ['mac_installer_distribution'], match_call[:additional_cert_types]
    assert_equal ['xyz.depollsoft.monkeyssh.private'], match_call[:app_identifier]
    assert match_call[:readonly]

    build_call = @harness.calls.find { |name, _| name == :build_mac_app }.last
    assert_equal 'app-store', build_call[:export_method]
    assert_includes build_call[:xcargs], 'PRODUCT_BUNDLE_IDENTIFIER=xyz.depollsoft.monkeyssh.private'
    assert_includes build_call[:xcargs], 'APP_DISPLAY_NAME=MonkeySSH'
    refute_includes build_call[:xcargs], 'PRODUCT_NAME='
    # Where `flutter build macos` puts them and CI caches them.
    assert_equal '../build/macos/SourcePackages', build_call[:cloned_source_packages_path]
  end

  def test_beta_writes_followup_metadata_and_uploads_to_osx_testflight
    Dir.mktmpdir do |dir|
      followup = File.join(dir, 'followup.json')
      ENV['FLUTTY_BUILD_NAME'] = '1.2.3'
      ENV['BUILD_NUMBER'] = '456'
      ENV['FLUTTY_PR_NUMBER'] = '1256'
      ENV['FLUTTY_PR_TITLE'] = 'Add macOS support'
      ENV['FLUTTY_TESTFLIGHT_METADATA_PATH'] = followup

      @harness.beta(scheme: 'Private', pkg_path: '/tmp/MonkeySSH.pkg')

      pilot_call = @harness.calls.find { |name, _| name == :pilot }.last
      assert_equal 'osx', pilot_call[:app_platform]
      assert_equal '/tmp/MonkeySSH.pkg', pilot_call[:pkg]
      assert pilot_call[:skip_waiting_for_build_processing]

      metadata = TestflightDelivery.read(
        followup,
        app_identifier: 'xyz.depollsoft.monkeyssh.private',
        version: '1.2.3',
        build_number: '456',
      )
      assert_includes metadata[:changelog], 'PR #1256: Add macOS support'
      assert_equal metadata[:changelog], metadata[:localized_build_info][:'en-US'][:whats_new]
    end
  end

  def test_finish_testflight_waits_for_mac_os_build_and_distributes_osx
    Dir.mktmpdir do |dir|
      followup = File.join(dir, 'followup.json')
      ENV['FLUTTY_BUILD_NAME'] = '1.2.3'
      ENV['BUILD_NUMBER'] = '456'
      File.write(followup, JSON.generate(TestflightDelivery.metadata(
        app_identifier: 'xyz.depollsoft.monkeyssh.private',
        version: '1.2.3',
        build_number: '456',
        changelog: 'Changes',
        localized_build_info: {'en-US' => {whats_new: 'Changes'}},
      )))
      watched = nil
      processed = Struct.new(:app_version, :version).new('1.2.3', '456')
      original_find = Spaceship::ConnectAPI::App.method(:find)
      original_wait = FastlaneCore::BuildWatcher.method(:wait_for_build_processing_to_be_complete)
      Spaceship::ConnectAPI::App.define_singleton_method(:find) { |*| Struct.new(:id).new('app-id') }
      FastlaneCore::BuildWatcher.define_singleton_method(:wait_for_build_processing_to_be_complete) do |**kwargs|
        watched = kwargs
        processed
      end
      begin
        @harness.finish_testflight(scheme: 'Private', metadata_path: followup)
      ensure
        Spaceship::ConnectAPI::App.define_singleton_method(:find, original_find)
        FastlaneCore::BuildWatcher.define_singleton_method(:wait_for_build_processing_to_be_complete, original_wait)
      end

      assert_equal 'MAC_OS', watched[:platform]
      pilot_call = @harness.calls.find { |name, _| name == :pilot }.last
      assert_equal 'osx', pilot_call[:app_platform]
      assert pilot_call[:distribute_only]
    end
  end

  def test_release_syncs_metadata_and_submits_when_macos_screenshots_exist
    ENV['FLUTTY_BUILD_NAME'] = '1.2.3'
    ENV['APP_REVIEW_CONTACT_FIRST_NAME'] = 'Jane'
    ENV['APP_REVIEW_CONTACT_LAST_NAME'] = 'Doe'
    ENV['APP_REVIEW_CONTACT_PHONE'] = '+15551234567'
    ENV['APP_REVIEW_CONTACT_EMAIL'] = 'review@example.com'

    created_review_detail = nil
    updated_localization = nil
    updated_copyright = nil

    screenshot_set = Struct.new(:app_screenshots).new([Object.new])
    localization = Object.new
    localization.define_singleton_method(:locale) { 'en-US' }
    localization.define_singleton_method(:update) { |attributes:| updated_localization = attributes }
    localization.define_singleton_method(:get_app_screenshot_sets) { [screenshot_set] }

    version = Object.new
    version.define_singleton_method(:get_app_store_version_localizations) { [localization] }
    version.define_singleton_method(:update) { |attributes:| updated_copyright = attributes }
    version.define_singleton_method(:fetch_app_store_review_detail) { nil }
    version.define_singleton_method(:create_app_store_review_detail) do |attributes:|
      created_review_detail = attributes
    end

    app = Object.new
    app.define_singleton_method(:get_edit_app_store_version) do |platform:|
      raise 'wrong platform' unless platform == 'MAC_OS'

      version
    end
    app.define_singleton_method(:get_live_app_store_version) do |platform:, includes:|
      raise 'wrong platform' unless platform == 'MAC_OS' && includes.nil?

      Object.new
    end

    original_app_find = Spaceship::ConnectAPI::App.method(:find)
    Spaceship::ConnectAPI::App.define_singleton_method(:find) { |_| app }
    begin
      @harness.release(scheme: 'Production', pkg_path: '/tmp/MonkeySSH.pkg', skip_metadata: 'false')
    ensure
      Spaceship::ConnectAPI::App.define_singleton_method(:find, original_app_find)
    end

    refute_empty updated_copyright['copyright']
    refute_empty updated_localization['description']
    refute_empty updated_localization['whats_new']
    assert_equal 'Jane', created_review_detail['contact_first_name']
    assert_equal 'review@example.com', created_review_detail['contact_email']
    assert_equal false, created_review_detail['demo_account_required']
    refute_empty created_review_detail['notes']

    deliver_call = @harness.calls.find { |name, _| name == :deliver }.last
    assert_equal 'osx', deliver_call[:platform]
    assert_equal '/tmp/MonkeySSH.pkg', deliver_call[:pkg]
    assert_equal 'xyz.depollsoft.monkeyssh', deliver_call[:app_identifier]
    assert deliver_call[:submit_for_review]
    assert deliver_call[:force]
    assert deliver_call[:skip_screenshots]
    refute deliver_call[:overwrite_screenshots]
    refute deliver_call.key?(:app_review_information)
  end

  def test_release_skips_review_submission_when_macos_screenshots_are_missing
    deliver_call = release_without_published_screenshots
    refute deliver_call[:submit_for_review]
    assert deliver_call[:skip_screenshots]
  end

  def test_release_uploads_restored_macos_screenshots_and_submits
    restored_pages('01_mac.png')
    deliver_call = release_without_published_screenshots
    assert deliver_call[:submit_for_review]
    refute deliver_call[:skip_screenshots]
    assert deliver_call[:overwrite_screenshots]
    assert deliver_call[:screenshots_path].end_with?('/macos/fastlane/screenshots')

    # A release of the app alone leaves the listing as it is.
    deliver_call = release_without_published_screenshots(skip_metadata: 'true')
    assert deliver_call[:skip_screenshots]
    refute deliver_call[:submit_for_review]
  end

  def release_without_published_screenshots(skip_metadata: 'false')
    ENV['FLUTTY_BUILD_NAME'] = '1.2.3'

    localization = Object.new
    localization.define_singleton_method(:locale) { 'en-US' }
    localization.define_singleton_method(:update) { |attributes:| attributes }
    localization.define_singleton_method(:get_app_screenshot_sets) { [] }

    version = Object.new
    version.define_singleton_method(:get_app_store_version_localizations) { [localization] }
    version.define_singleton_method(:update) { |attributes:| attributes }

    app = Object.new
    app.define_singleton_method(:get_edit_app_store_version) { |platform:| version }
    app.define_singleton_method(:get_live_app_store_version) { |platform:, includes:| nil }

    original_app_find = Spaceship::ConnectAPI::App.method(:find)
    Spaceship::ConnectAPI::App.define_singleton_method(:find) { |_| app }
    begin
      @harness.release(scheme: 'Production', pkg_path: '/tmp/MonkeySSH.pkg', skip_metadata: skip_metadata)
    ensure
      Spaceship::ConnectAPI::App.define_singleton_method(:find, original_app_find)
    end

    @harness.calls.reverse.find { |name, _| name == :deliver }.last
  end

  def test_regenerate_profiles_enables_missing_macos_platform_and_regenerates_certs
    created = []
    app = Struct.new(:id, :versions) do
      def get_app_store_versions(filter:, includes:)
        raise 'wrong platform' unless filter == {platform: 'MAC_OS'} && includes.nil?

        versions
      end
    end.new('asc-app-id', [])

    original_bundle_find = Spaceship::ConnectAPI::BundleId.method(:find)
    original_app_find = Spaceship::ConnectAPI::App.method(:find)
    original_post_version = Spaceship::ConnectAPI.method(:post_app_store_version)
    Spaceship::ConnectAPI::BundleId.define_singleton_method(:find) { |_| Object.new }
    Spaceship::ConnectAPI::App.define_singleton_method(:find) { |_| app }
    Spaceship::ConnectAPI.define_singleton_method(:post_app_store_version) { |**kwargs| created << kwargs }
    begin
      @harness.regenerate_profiles(scheme: 'Private')
    ensure
      Spaceship::ConnectAPI::BundleId.define_singleton_method(:find, original_bundle_find)
      Spaceship::ConnectAPI::App.define_singleton_method(:find, original_app_find)
      Spaceship::ConnectAPI.define_singleton_method(:post_app_store_version, original_post_version)
    end

    assert_equal 1, created.length
    assert_equal 'asc-app-id', created.first[:app_id]
    assert_equal 'MAC_OS', created.first[:attributes][:platform]
    assert_match(/\A\d+\.\d+\.\d+\z/, created.first[:attributes][:versionString])

    match_call = @harness.calls.find { |name, _| name == :match }.last
    assert_equal 'macos', match_call[:platform]
    assert_equal ['mac_installer_distribution'], match_call[:additional_cert_types]
    refute match_call[:readonly]
    assert match_call[:force]
  end
end
