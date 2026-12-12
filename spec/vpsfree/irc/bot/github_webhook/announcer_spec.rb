# frozen_string_literal: true

require 'spec_helper'

RSpec.describe VpsFree::Irc::Bot::GitHubWebHook::Announcer do
  it 'keeps legacy channel lists unrestricted by event type and branch' do
    channels = described_class.normalize_channels(
      '#vpsadminos' => ['vpsfreecz/vpsadminos']
    )

    expect(
      described_class.announce_in_channel?(
        channels['#vpsadminos'],
        push_event(
          repository: 'vpsfreecz/vpsadminos',
          default_branch: 'master',
          ref: 'refs/heads/feature'
        )
      )
    ).to be(true)

    expect(
      described_class.announce_in_channel?(
        channels['#vpsadminos'],
        create_event(repository: 'vpsfreecz/vpsadminos')
      )
    ).to be(true)
  end

  it 'accepts pushes to the configured repository default branch' do
    expect(
      described_class.announce_in_channel?(
        filtered_channel,
        push_event(default_branch: 'master', ref: 'refs/heads/master')
      )
    ).to be(true)
  end

  it 'rejects pushes to non-default branches' do
    expect(
      described_class.announce_in_channel?(
        filtered_channel,
        push_event(default_branch: 'master', ref: 'refs/heads/topic')
      )
    ).to be(false)
  end

  it 'keeps issues and pull requests in filtered channels' do
    expect(described_class.announce_in_channel?(filtered_channel, issue_event)).to be(true)
    expect(described_class.announce_in_channel?(filtered_channel, pull_request_event)).to be(true)
  end

  it 'rejects event types that are not allowed in filtered channels' do
    expect(described_class.announce_in_channel?(filtered_channel, create_event)).to be(false)
    expect(described_class.announce_in_channel?(filtered_channel, delete_event)).to be(false)
    expect(described_class.announce_in_channel?(filtered_channel, fork_event)).to be(false)
  end

  it 'requires a repository default branch for default-branch push matching' do
    expect(
      described_class.announce_in_channel?(
        filtered_channel,
        push_event(default_branch: nil, ref: 'refs/heads/master')
      )
    ).to be(false)
  end

  it 'normalizes string and symbol keys and ignored-user values' do
    configs = [
      { repositories: ['vpsfreecz/web'], ignored_users: [:automation] },
      { 'repositories' => ['vpsfreecz/web'], 'ignored_users' => ['automation'] }
    ].map { |config| described_class.normalize_channel_config(config) }

    expect(configs.map(&:ignored_users)).to eq([['automation'], ['automation']])
    expect(described_class.normalize_channel_config(configs.first)).to equal(configs.first)
  end

  it 'preserves exact legacy rendering for absent and empty ignored lists' do
    event = push_event(commits: Array.new(11) { push_commit('github-actions[bot]') }, sender: 'github-actions[bot]')
    configs = [
      ['vpsfreecz/web'],
      { repositories: ['vpsfreecz/web'] },
      { repositories: ['vpsfreecz/web'], ignored_users: [] }
    ]

    configs.each do |config|
      expect(described_class.announcement_in_channel(config, event)).to eq(event.to_s)
    end
  end

  it 'keeps human and unknown authors despite an ignored sender or contradictory email' do
    event = push_event(
      sender: 'github-actions[bot]',
      commits: [
        push_commit('github-actions[bot]', message: 'Ignored'),
        push_commit('human', email: 'github-actions[bot]@users.noreply.github.com', message: 'Human'),
        push_commit(nil, message: 'Unknown')
      ]
    )
    text = announcement(event)

    expect(text).to include('pushed 2 announced commits (1 ignored)')
    expect(text).to include('Tester: Human', 'Tester: Unknown')
    expect(text).not_to include('Tester: Ignored')
    expect(text.index('Tester: Human')).to be < text.index('Tester: Unknown')
  end

  it 'ignores original authors without consulting sender, pusher or committer' do
    event = push_event(
      sender: 'human',
      commits: [
        push_commit('github-actions[bot]', email: 'human@example.org'),
        push_commit(nil, email: '41898282+github-actions[bot]@users.noreply.github.com'),
        push_commit('', email: 'github-actions[bot]@users.noreply.github.com')
      ]
    )

    expect(announcement(event)).to be_nil
  end

  [false, true].product([false, true], ['human', 'github-actions[bot]']).each do |forced, distinct, sender|
    it "suppresses all-ignored pushes with forced=#{forced}, distinct=#{distinct}, sender=#{sender}" do
      event = push_event(
        forced: forced, sender: sender, commits: [push_commit('github-actions[bot]', distinct: distinct)]
      )

      expect(announcement(event)).to be_nil
    end
  end

  it 'caps active-filter output at ten even when no authors are excluded' do
    event = push_event(commits: Array.new(11) { |i| push_commit('human', message: "Human #{i}") })
    text = announcement(event)

    expect(text).to include('pushed 11 commits', '...and 1 more commits')
    expect(text.lines.grep(/Tester: Human/).length).to eq(10)
    expect(text).not_to include('announced', 'Human 10')
  end

  it 'keeps exact and case-sensitive ignored-user matching' do
    event = push_event(commits: [push_commit('GitHub-actions[bot]'), push_commit(' github-actions[bot]')])

    expect(announcement(event)).to include('pushed 2 commits')
  end

  it 'filters originally empty eligible pushes by sender and keeps legacy ref updates' do
    human = push_event(commits: [], sender: 'human')
    ignored = push_event(commits: [], sender: 'github-actions[bot]')

    expect(announcement(human)).to eq(human.to_s)
    expect(announcement(ignored)).to be_nil
  end

  it 'keeps the repository, event-type and branch gates before filtering' do
    events = [
      push_event(repository: 'other/web'),
      push_event(ref: 'refs/heads/topic'),
      create_event
    ]

    events.each { |event| expect(announcement(event, config: filtered_channel)).to be_nil }
  end

  %i[create_event delete_event fork_event issue_event pull_request_event].each do |factory|
    it "filters #{factory} by sender rather than creator" do
      ignored = send(factory, sender: 'github-actions[bot]')
      human = send(factory, sender: 'human')
      unknown = send(factory, sender: nil)

      expect(announcement(ignored)).to be_nil
      expect(announcement(human)).to eq(human.to_s)
      expect(announcement(unknown)).to eq(unknown.to_s)
    end
  end

  it 'does not alter a shared event across different channel orders' do
    event = push_event(commits: [push_commit('github-actions[bot]'), push_commit('human')])
    original = Marshal.dump(event)
    configs = [ignored_channel, ['vpsfreecz/web']]

    [configs, configs.reverse].each do |ordered|
      texts = ordered.map { |config| described_class.announcement_in_channel(config, event) }

      expect(texts).to include(event.to_s)
      expect(texts).to include(announcement(event))
      expect(Marshal.dump(event)).to eq(original)
    end
  end

  it 'skips both sending and logging for a suppressed announcement' do
    event = push_event(commits: [push_commit('github-actions[bot]')])
    announcer, = announcer_for(event)

    allow(announcer).to receive(:log_mutable_send)
    announcer.check
    expect(announcer).not_to have_received(:log_mutable_send)
  end

  it 'passes only numbered filtered text to the send-and-log boundary' do
    event = push_event(commits: [push_commit('github-actions[bot]', message: 'Ignored'), push_commit('human')])
    announcer, channel = announcer_for(event)
    expected = [
      '[1/3] [web] sender pushed 1 announced commit (1 ignored) to master',
      '[2/3] web/master 111111111 Tester: Update site',
      '[3/3] https://github.com/vpsfreecz/web/compare/a...b'
    ].join("\n")

    allow(announcer).to receive(:log_mutable_send)
    allow(announcer).to receive(:p)
    announcer.check
    expect(announcer).to have_received(:log_mutable_send) do |target, text, type|
      expect(target).to equal(channel)
      expect(text.to_s).to eq(expected)
      expect(type).to eq(:notice)
    end
  end

  describe 'ignoring pushes that modify only a configured file' do
    let(:channel_config) { ignored_channel.merge(ignore_pushes_modifying_only: { 'vpsfreecz/web' => 'flake.lock' }) }

    it 'normalizes string and symbol keys and compares the entire path literally' do
      path = 'config/Nix deps.lock'
      configs = [
        { 'repositories' => ['vpsfreecz/web'], 'ignore_pushes_modifying_only' => { 'vpsfreecz/web' => path } },
        { repositories: ['vpsfreecz/web'], ignore_pushes_modifying_only: { 'vpsfreecz/web': path } }
      ]

      configs.each do |config|
        event = push_event(commits: [push_commit('human', changes: file_changes(path))])

        expect(announcement(event, config: config)).to be_nil
      end
    end

    [nil, [], false, { 'web' => 'flake.lock' }, { 1 => 'flake.lock' }, { 'vpsfreecz/web' => ['flake.lock'] },
     { "vpsfreecz/we\0b" => 'flake.lock' },
     { 'vpsfreecz/web' => '' }, { 'vpsfreecz/web' => '/flake.lock' }, { 'vpsfreecz/web' => './flake.lock' },
     { 'vpsfreecz/web' => 'config/../flake.lock' }, { 'vpsfreecz/web' => 'config//flake.lock' }].each do |value|
      it "rejects a malformed configuration (#{value.inspect})" do
        expect do
          described_class.normalize_channel_config('ignore_pushes_modifying_only' => value)
        end.to raise_error(ArgumentError, /ignore_pushes_modifying_only/)
      end
    end

    it 'suppresses a single lock commit with an arbitrary subject and author' do
      config = channel_config.except(:ignored_users)
      event = push_event(commits: [push_commit(nil, message: 'A manual update', changes: file_changes)])

      expect(announcement(event, config: config)).to be_nil
    end

    it 'sends and logs a lock-only fast-forward only in the channel without the rule' do
      commits = [
        push_commit('human', distinct: false, changes: file_changes),
        push_commit('automation', distinct: false, changes: file_changes)
      ]
      event = push_event(commits: commits)
      channels = { '#vpsfree' => channel_config, '#vpsadminos' => ['vpsfreecz/web'] }
      announcer, _, other_channel = announcer_for(event, channels: channels)

      allow(announcer).to receive(:log_mutable_send)
      allow(announcer).to receive(:p)
      announcer.check

      expect(announcer).to have_received(:log_mutable_send)
        .with(other_channel, VpsFree::Irc::Bot::MultiLine.new(event.to_s), :notice).once
      expect(announcer).to have_received(:log_mutable_send).once
    end

    it 'preserves announcements when the rule is absent or empty' do
      event = push_event(commits: [push_commit('human', changes: file_changes)])
      empty_rules = channel_config.merge(ignore_pushes_modifying_only: {})

      expect(announcement(event, config: empty_rules)).to eq(announcement(event))
      expect(announcement(event)).not_to be_nil
      expect(announcement(event, config: ['vpsfreecz/web'])).to eq(event.to_s)
    end

    it 'keeps the previous announcement for other selected repositories' do
      %w[vpsfreecz/other vpsfreecz/Web].each do |repository|
        event = push_event(repository: repository, commits: [push_commit('human', changes: file_changes)])
        config = ignored_channel.merge(repositories: ['vpsfreecz/web', repository])

        expect(announcement(event, config: config.merge(channel_config.slice(:ignore_pushes_modifying_only))))
          .to eq(announcement(event, config: config))
      end
    end

    it 'applies a channel-wide pattern to newly selected repositories, including dot-prefixed names' do
      config = channel_config.merge(ignore_pushes_modifying_only: { '*/*': 'flake.lock' })

      %w[acme/tools acme/.github].each do |repository|
        event = push_event(repository: repository, commits: [push_commit('human', changes: file_changes)])
        expanded = config.merge(repositories: ['vpsfreecz/web', repository])

        expect(described_class.announce_in_channel?(config, event)).to be(false)
        expect(announcement(event, config: config)).to be_nil
        expect(described_class.announce_in_channel?(expanded, event)).to be(true)
        expect(announcement(event, config: expanded.except(:ignore_pushes_modifying_only))).not_to be_nil
        expect(announcement(event, config: expanded)).to be_nil
      end
    end

    it 'matches an owner-scoped pattern case-sensitively' do
      matches = %w[vpsfreecz/web vpsfreecz/tools]
      others = %w[VpsFreeCZ/web acme/web]
      config = ignored_channel.merge(repositories: matches + others)
      scoped = config.merge(ignore_pushes_modifying_only: { 'vpsfreecz/*' => 'flake.lock' })

      matches.each do |repository|
        event = push_event(repository: repository, commits: [push_commit('human', changes: file_changes)])

        expect(announcement(event, config: scoped)).to be_nil
      end
      others.each do |repository|
        event = push_event(repository: repository, commits: [push_commit('human', changes: file_changes)])

        expect(announcement(event, config: scoped)).to eq(announcement(event, config: config))
      end
    end

    it 'tests each matching rule against the entire push in either rule order' do
      base = ignored_channel.merge(repositories: ['acme/tools'])
      rules = { '*/*' => 'flake.lock', 'acme/tools' => 'inputs.lock' }
      lock_commits = rules.values.map { |path| push_commit('human', changes: file_changes(path)) }
      mixed = push_event(repository: 'acme/tools', commits: lock_commits)

      [rules, rules.to_a.reverse.to_h].each do |ordered_rules|
        config = base.merge(ignore_pushes_modifying_only: ordered_rules)
        lock_commits.each do |commit|
          event = push_event(repository: 'acme/tools', commits: [commit])

          expect(announcement(event, config: config)).to be_nil
        end
        expect(announcement(mixed, config: config)).to eq(announcement(mixed, config: base))
      end
    end

    it 'treats file path metacharacters literally' do
      config = channel_config.merge(ignore_pushes_modifying_only: { '*/*' => '*.lock' })
      literal = push_event(commits: [push_commit('human', changes: file_changes('*.lock'))])
      ordinary = push_event(commits: [push_commit('human', changes: file_changes('flake.lock'))])

      expect(announcement(literal, config: config)).to be_nil
      expect(announcement(ordinary, config: config)).to eq(announcement(ordinary))
    end

    it 'checks source changes after the display limit, including changes by ignored authors' do
      locks = Array.new(11) { push_commit('human', message: 'Lock update', changes: file_changes) }
      source = push_commit('github-actions[bot]', changes: file_changes('src/app.rb'))
      event = push_event(commits: locks + [source])
      original = announcement(event)

      expect(announcement(event, config: channel_config)).to eq(original)
      expect(original).to include('pushed 11 announced commits (1 ignored)', 'Tester: Lock update', '/compare/a...b')
    end

    it 'keeps the previous announcement for other or incomplete changes' do
      [
        file_changes('Flake.lock'), file_changes('sub/flake.lock'),
        file_changes('flake.lock', 'src/app.rb'),
        file_changes.merge('added' => ['src/app.rb']),
        file_changes.merge('removed' => ['src/app.rb']),
        file_changes.merge('added' => ['flake.lock'], 'removed' => ['old.lock'], 'modified' => []),
        file_changes.merge('added' => ['flake.lock'], 'modified' => []),
        file_changes.merge('removed' => ['flake.lock'], 'modified' => []),
        file_changes.merge('modified' => []),
        {}
      ].each do |changes|
        event = push_event(commits: [push_commit('human', message: 'inputs: update all', changes: changes)])

        expect(announcement(event, config: channel_config)).to eq(announcement(event)), changes.inspect
      end
    end

    it 'keeps the previous announcement for other push and event types' do
      lock = push_commit('human', changes: file_changes)
      events = [
        push_event(commits: [], sender: 'github-actions[bot]'), push_event(commits: []),
        push_event(commits: [lock], ref: 'refs/tags/release'), push_event(commits: [lock], forced: true),
        push_event(commits: [lock], created: true), push_event(commits: [lock], deleted: true),
        issue_event(sender: 'github-actions[bot]'), pull_request_event
      ]

      events.each do |event|
        expect(announcement(event, config: channel_config)).to eq(announcement(event))
      end
    end
  end

  def ignored_channel
    { repositories: ['vpsfreecz/web'], ignored_users: ['github-actions[bot]'] }
  end

  def announcement(event, config: ignored_channel)
    described_class.announcement_in_channel(config, event)
  end

  def announcer_for(event, channels: { '#vpsfree' => ignored_channel })
    targets = channels.keys.map { |name| instance_double(Cinch::Channel, name: name) }
    announcer = described_class.allocate
    allow(announcer).to receive_messages(
      bot: instance_double(Cinch::Bot, channels: targets),
      config: { channels: channels }
    )
    allow(described_class).to receive(:get_event).and_return(event)
    [announcer, *targets]
  end

  def filtered_channel
    channels = described_class.normalize_channels(
      '#vpsfree' => {
        'repositories' => ['vpsfreecz/web'],
        'event_types' => %w[push issues pull_request],
        'default_branch_only' => true
      }
    )

    channels['#vpsfree']
  end

  def push_event(ref: 'refs/heads/master', repository: 'vpsfreecz/web', default_branch: 'master',
                 sender: 'sender', commits: [push_commit('human')], forced: false, created: false, deleted: false)
    event(
      'push',
      repository,
      default_branch,
      'ref' => ref,
      'before' => '0000000000000000000000000000000000000000',
      'after' => '1111111111111111111111111111111111111111',
      'created' => created,
      'deleted' => deleted,
      'forced' => forced,
      'compare' => 'https://github.com/vpsfreecz/web/compare/a...b',
      'commits' => commits,
      'sender' => user(sender)
    )
  end

  def push_commit(username, email: 'tester@example.org', distinct: true, message: 'Update site', changes: {})
    {
      'id' => '1111111111111111111111111111111111111111',
      'message' => message,
      'distinct' => distinct,
      'author' => { 'name' => 'Tester', 'email' => email, 'username' => username },
      'committer' => { 'name' => 'Human', 'username' => 'human' }
    }.merge(changes)
  end

  def file_changes(*modified)
    { 'added' => [], 'removed' => [], 'modified' => modified.empty? ? ['flake.lock'] : modified }
  end

  def issue_event(sender: 'sender')
    event(
      'issues',
      'vpsfreecz/web',
      'master',
      'action' => 'opened',
      'issue' => {
        'id' => 1,
        'number' => 42,
        'title' => 'Issue',
        'state' => 'open',
        'html_url' => 'https://github.com/vpsfreecz/web/issues/42',
        'user' => user('github-actions[bot]')
      },
      'sender' => user(sender)
    )
  end

  def pull_request_event(sender: 'sender')
    event(
      'pull_request',
      'vpsfreecz/web',
      'master',
      'action' => 'opened',
      'number' => 7,
      'pull_request' => {
        'id' => 2,
        'number' => 7,
        'title' => 'PR',
        'state' => 'open',
        'html_url' => 'https://github.com/vpsfreecz/web/pull/7',
        'user' => user('github-actions[bot]')
      },
      'sender' => user(sender)
    )
  end

  def create_event(repository: 'vpsfreecz/web', sender: 'sender')
    event(
      'create',
      repository,
      'master',
      'ref_type' => 'branch',
      'ref' => 'topic',
      'master_branch' => 'master',
      'description' => nil,
      'sender' => user(sender)
    )
  end

  def delete_event(sender: 'sender')
    event(
      'delete',
      'vpsfreecz/web',
      'master',
      'ref_type' => 'branch',
      'ref' => 'topic',
      'sender' => user(sender)
    )
  end

  def fork_event(sender: 'sender')
    event(
      'fork',
      'vpsfreecz/web',
      'master',
      'forkee' => repository('forker/web', 'master'),
      'sender' => user(sender)
    )
  end

  def event(type, repository_name, default_branch, attrs)
    VpsFree::Irc::Bot::GitHubWebHook::Event.parse(
      type,
      {
        'sender' => user('sender'),
        'repository' => repository(repository_name, default_branch),
        'pusher' => { 'name' => 'human' },
        'head_commit' => push_commit('human')
      }.merge(attrs)
    )
  end

  def repository(full_name, default_branch)
    owner_name, name = full_name.split('/', 2)

    {
      'id' => 100,
      'name' => name,
      'full_name' => full_name,
      'html_url' => "https://github.com/#{full_name}",
      'description' => 'Repository',
      'default_branch' => default_branch,
      'owner' => user(owner_name)
    }
  end

  def user(login)
    {
      'id' => 200,
      'login' => login,
      'html_url' => "https://github.com/#{login}"
    }
  end
end
