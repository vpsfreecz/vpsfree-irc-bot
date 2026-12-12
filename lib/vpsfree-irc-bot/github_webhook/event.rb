module VpsFree::Irc::Bot::GitHubWebHook
  module Helpers
    def extract(payload, *attrs)
      attrs.each do |attr|
        instance_variable_set("@#{attr}", payload[attr.to_s])
      end
    end
  end

  class Event
    include Helpers

    class << self
      # Register class handler for event type
      # @param type [Symbol]
      # @param klass [Class]
      def register(type, klass)
        @events ||= {}
        @events[type.to_s] = klass
      end

      # Parse event type and payload
      # @param type [String]
      # @param payload [Hash]
      # @return [Event, nil]
      def parse(type, payload)
        klass = Event.for(type)

        if klass.nil?
          puts "event type '#{type}' is not supported"
          return
        end

        klass.new(type, payload)
      end

      # Return class for event type
      # @param type [String]
      # @return [Class, nil]
      def for(type)
        @events[type]
      end

      # Use in subclass to register event type
      # @param type [Symbol]
      def event(type)
        Event.register(type, self)
      end

      # Attributes to automatically extract from payload
      attr_reader :to_extract

      # Select attributes for auto-extraction from payload
      def extract(*attrs)
        @to_extract = attrs
        attr_reader(*attrs)
      end
    end

    attr_reader :type, :sender, :repository

    # @param type [String]
    # @param payload [Hash]
    def initialize(type, payload)
      @type = type
      @sender = User.new(payload['sender'])
      @repository = Repository.new(payload['repository']) if payload['repository']
      extract(payload, *self.class.to_extract) if self.class.to_extract
      parse(payload)
    end

    def parse(payload)
      # reimplement
    end

    def announce?
      true
    end

    def default_branch?
      false
    end
  end

  class User
    include Helpers

    attr_reader :id, :login, :html_url

    def initialize(data)
      extract(data, *%i[id login html_url])
    end
  end

  class Repository
    include Helpers

    attr_reader :id, :name, :full_name, :owner, :html_url, :description,
                :default_branch

    def initialize(data)
      extract(data, *%i[id name full_name html_url description default_branch])
      @owner = User.new(data['owner'])
    end
  end

  class Commit
    Author = Struct.new(:name, :email, :username) do
      def login
        return username if username.is_a?(String) && !username.empty?
        return nil unless username.nil? || username == ''
        return nil unless email.is_a?(String)

        email.match(/\A(?:\d+\+)?([^+@\s]+)@users\.noreply\.github\.com\z/)&.[](1)
      end
    end

    include Helpers

    attr_reader :id, :message, :author, :distinct, :added, :removed, :modified

    def initialize(data)
      extract(data, *%i[id message distinct added removed modified])
      @author = Author.new(
        data['author']['name'], data['author']['email'], data['author']['username']
      )
    end

    def modifies_only?(path)
      added == [] && removed == [] && modified == [path]
    end
  end

  class Issue
    include Helpers

    attr_reader :id, :number, :title, :state, :html_url

    def initialize(data)
      extract(data, *%i[id number title state html_url])
      @user = User.new(data['user'])
    end
  end

  class PullRequest
    include Helpers

    attr_reader :id, :number, :title, :state, :html_url

    def initialize(data)
      extract(data, *%i[id number title state html_url])
      @user = User.new(data['user'])
    end
  end

  class CreateEvent < Event
    event :create
    extract(*%i[ref_type ref master_branch description])

    def to_s
      <<~END
        [#{repository.name}] #{sender.login} created #{ref_type} #{ref}
        [#{repository.name}] #{repository.html_url}
      END
    end
  end

  class DeleteEvent < Event
    event :delete
    extract(*%i[ref_type ref])

    def to_s
      <<~END
        [#{repository.name}] #{sender.login} deleted #{ref_type} #{ref}
        [#{repository.name}] #{repository.html_url}
      END
    end
  end

  class PushEvent < Event
    event :push
    extract(*%i[ref before after created deleted forced compare])
    attr_reader :branch, :commits

    COUNT = 10
    WEBHOOK_COMMIT_LIMIT = 2048

    def parse(data)
      @commits = data['commits'].map { |v| Commit.new(v) }
      @size = data.fetch('size', commits.length)
      @branch = branch_from_ref
    end

    def modifies_only?(path)
      return false unless ref.start_with?('refs/heads/') && created == false && deleted == false && forced == false

      # GitHub can truncate the commit list at the webhook limit.
      return false if commits.empty? || commits.length >= WEBHOOK_COMMIT_LIMIT
      return false unless @size.is_a?(Integer) && @size == commits.length

      commits.all? { |commit| commit.modifies_only?(path) }
    end

    def to_s
      ret = ''
      ret << "[#{repository.name}] #{sender.login} "

      if forced || fast_forward?
        ret << ref_update_message(forced ? 'force-pushed' : 'fast-forwarded')
        return ret
      end

      ret << 'pushed '
      ret << "#{commits.length} #{noun(commits.length, 'commit', 'commits')} "
      ret << "to #{branch}\n"

      show_count = commits.length == COUNT + 1 ? COUNT : COUNT - 1

      commits[0..show_count].each do |c|
        ret << "#{repository.name}/#{branch} "
        ret << "#{c.id[0..8]} #{c.author.name}: #{c.message.split("\n").first}"
        ret << "\n"
      end

      if commits.length > COUNT + 1
        ret << "#{repository.name}/#{branch} "
        ret << "...and #{commits.length - COUNT} more commits\n"
      end

      ret << compare
      ret
    end

    def fast_forward?
      commits.all? { |c| !c.distinct }
    end

    def filtered_to_s(retained_commits, ignored_count:)
      ref_update = forced || fast_forward?
      count = retained_commits.length
      summary = "#{count} #{noun(count, 'commit', 'commits')}"
      if ignored_count > 0
        summary = "#{count} announced #{noun(count, 'commit', 'commits')} (#{ignored_count} ignored)"
      end

      ret = "[#{repository.name}] #{sender.login} "
      if ref_update
        action = forced ? 'force-pushed' : 'fast-forwarded'
        ret << "#{action} #{branch} #{ref_update_range}\n"
        ret << "[#{repository.name}] #{summary}\n"
      else
        ret << "pushed #{summary} to #{branch}\n"
      end

      retained_commits.first(COUNT).each do |commit|
        ret << "#{repository.name}/#{branch} #{commit.id[0..8]} "
        ret << "#{commit.author.name}: #{commit.message.split("\n").first}\n"
      end

      if count > COUNT
        ret << "#{repository.name}/#{branch} ...and #{count - COUNT} more commits\n"
      end

      url = ref_update ? ref_update_url : compare
      ret << url if url
      ret
    end

    def announce?
      return false if commits.empty? && created
      return false if deleted

      true
    end

    def default_branch?
      repository.default_branch && ref == "refs/heads/#{repository.default_branch}"
    end

    def noun(n, singular, plural)
      n > 1 ? plural : singular
    end

    protected

    def ref_update_message(action)
      ret = "#{action} #{branch} #{ref_update_range}"
      url = ref_update_url
      ret << "\n#{url}" if url
      ret
    end

    def ref_update_range
      if usable_sha?(before)
        "from #{short_sha(before)} to #{short_sha(after)}"
      else
        "to #{short_sha(after)}"
      end
    end

    def ref_update_url
      return compare if present?(compare)

      if usable_sha?(before) && usable_sha?(after)
        return "#{repository.html_url}/compare/#{before}...#{after}"
      end

      "#{repository.html_url}/commit/#{after}" if usable_sha?(after)
    end

    def short_sha(sha)
      sha.to_s[0..8]
    end

    def usable_sha?(sha)
      present?(sha) && !sha.match?(/\A0+\z/)
    end

    def present?(value)
      !value.nil? && !value.empty?
    end

    def branch_from_ref
      if ref.start_with?('refs/heads/')
        ref.delete_prefix('refs/heads/')
      else
        ref.split('/').last
      end
    end
  end

  class ForkEvent < Event
    event :fork
    attr_reader :forkee

    def parse(data)
      @forkee = Repository.new(data['forkee'])
    end

    def to_s
      "#{repository.name} was forked by #{forkee.owner.login}"
    end
  end

  class IssuesEvent < Event
    event :issues
    extract(*%i[action])
    attr_reader :issue

    def parse(data)
      @issue = Issue.new(data['issue'])
    end

    def to_s
      <<~END
        [#{repository.name}] #{sender.login} #{action} issue ##{issue.number}
        #{issue.html_url}
      END
    end

    def announce?
      %w[opened deleted closed reopened].include?(action)
    end
  end

  class PullRequestEvent < Event
    event :pull_request
    extract(*%i[action number])
    attr_reader :pull_request

    def parse(data)
      @pull_request = PullRequest.new(data['pull_request'])
    end

    def to_s
      <<~END
        [#{repository.name}] #{sender.login} #{action} pull request ##{pull_request.number}
        #{pull_request.html_url}
      END
    end

    def announce?
      %w[opened deleted closed reopened].include?(action)
    end
  end
end
