# frozen_string_literal: true

require "rack/mime"

module Reprised
  # The class-level DSL, shared by apps and controllers: routes, filters, error handlers, conditions, settings, helpers,
  # and middleware. Definitions are recorded in order. When the app is finalized, their options compile into
  # conditions, in the app's context, and they compile into routers.
  module DSL
    VERBS = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "LINK", "UNLINK"].freeze
    # A route's or filter's options when it has none, shared rather than an empty Hash each.
    NO_OPTIONS = {}.freeze
    NO_CONDITIONS = [].freeze
    NO_GUARDS = [].freeze

    # Sinatra settings Reprised doesn't act on: each belongs in config.ru middleware or is gone. Setting one warns.
    IGNORED_SETTINGS = [
      :app_file, :bind, :empty_path_info, :host_authorization, :lock, :logging, :port, :protection,
      :public_dir, :quiet, :run, :server, :session_secret, :session_store,
      :sessions, :threaded, :traps
    ].freeze

    # The blocks compiled methods were defined from, by method (held only as long as the method is).
    def self.compiled_blocks = @compiled_blocks ||= ObjectSpace::WeakKeyMap.new

    # Where the next guard defined comes in the order guards run, across every app and controller.
    def self.next_guard_position = @guard_position = (@guard_position || 0) + 1

    def self.extended(base)
      base.instance_variable_set(:@definitions, { routes: [], before: [], after: [] })
      base.instance_variable_set(:@errors, {})
      base.instance_variable_set(:@error_statuses, {})
      base.instance_variable_set(:@conditions, {})
      base.instance_variable_set(:@pending_conditions, [])
      base.instance_variable_set(:@guards, {})
      base.instance_variable_set(:@route_defaults, NO_OPTIONS)
      base.instance_variable_set(:@middleware, [])
      base.instance_variable_set(:@extensions, [])
    end

    def inherited(subclass)
      super
      DSL.extended(subclass)
    end

    # -- Routes ---------------------------------------------------------------------------------------------------

    # `get` also answers HEAD, in its place among the HEAD routes.
    VERBS.each do |verb|
      head = verb == "GET"
      define_method(verb.downcase) { |path, options = {}, &block| add_route(verb, path, options, block, head:) }
    end

    # Defines one route for several verbs, and for each of several paths: `route :get, :post, "/session"`.
    # (Sinatra's own `route(verb, path, options)` is the one-verb form of this.) As with Sinatra::MultiRoute, its GET
    # route doesn't answer HEAD: list :head for that.
    def route(*verbs, paths, **options, &block)
      verbs.each { |verb| Array(paths).each { |path| add_route(verb.to_s.upcase, path, options, block) } }
    end

    # Options every route defined here takes, unless the route gives its own (or nil, to leave one out):
    # `route_defaults privilege: :user` in a controller whose pages all need an account. It comes before the routes, so
    # none are defined without them.
    def route_defaults(**options)
      ensure_definable!
      if definitions(:routes).any?(Route)
        raise ArgumentError, "route_defaults must come before the routes it applies to (#{self})"
      end

      @route_defaults = @route_defaults.merge(options).freeze
    end

    # The routes defined here, in order. (An app's `routes` is its whole table, mounted controllers' included.)
    def routes = definitions(:routes)

    # The routes, before filters, or after filters (+kind+ :routes, :before, :after) defined here, in order, with
    # Mount markers where controllers were mounted.
    def definitions(kind) = @definitions.fetch(kind)

    # A WebSocket endpoint: the block runs with the connection once the request is upgraded, in the request's scope.
    # Other requests for the path move on to the next route. Options go to async-websocket's Rack adapter (handler:,
    # protocols:, extensions:), and the app must run under an Async server, such as Falcon.
    #
    # A browser sends a page's cookies with a WebSocket upgrade whichever site the page is on, so the upgrade gets
    # the cross-origin check (Reprised::CSRF) whatever the csrf setting: another site's page can't open a connection
    # as the user. `csrf: false` lets other origins connect, and `set :csrf, :report` only reports them.
    #
    #   websocket "/live/:channel" do |connection|
    #     while (message = connection.read)
    #       connection.write(message)
    #       connection.flush
    #     end
    #   end
    def websocket(path, options = {}, **adapter_options, &block)
      raise ArgumentError, "websocket #{path} needs a block" unless block

      require "async/websocket/adapters/rack"
      adapter = ::Async::WebSocket::Adapters::Rack
      options = options.merge(csrf: adapter_options.delete(:csrf)) if adapter_options.key?(:csrf)
      handler = compile_method("WEBSOCKET #{path}", block)
      condition { adapter.websocket?(env) }
      add_route("GET", path, options, proc {
        # The block runs once the connection is upgraded, after the route has returned, so it keeps the route's params.
        scope = self
        route_params = params.dup
        halt(adapter.open(env, **adapter_options) do |connection|
          scope.instance_variable_set(:@params, route_params)
          Reprised.with_current(scope) { Action.call(handler, scope, [connection]) }
        end)
      }, source_location: block.source_location, websocket: true)
    end

    # -- Filters --------------------------------------------------------------------------------------------------

    def before(path = nil, **options, &block) = add_filter(:before, path, options, block)
    def after(path = nil, **options, &block) = add_filter(:after, path, options, block)
    # The filters defined here, by type. (An app's `filters` include its mounted controllers'.)
    def filters = { before: definitions(:before), after: definitions(:after) }

    # -- Errors ---------------------------------------------------------------------------------------------------

    # Handles exceptions of the given classes, responses with the given statuses (or ranges of them), or, with no
    # arguments, any exception. The block may take the exception.
    #
    # For exception classes, `status:` is the status they and their subclasses answer with rather than 500, set before
    # any handler runs. So a handler that returns nil (or no block at all) leaves the response to that status's
    # handler, and dump_errors! leaves out the ones that aren't server errors. `log: false` makes a server error an
    # expected one (a maintenance page's 503): dump_errors! leaves it out, and the exception page doesn't show it.
    #
    #   error(MissingPrivilege, status: 401)                        # answered by error(401)
    #   error(Maintenance, status: 503, log: false) { erb :maintenance }
    def error(*keys, status: nil, log: true, &block)
      ensure_definable!
      keys = keys.flat_map { Array(it) }
      if status || !log
        declare_error_status(keys, status, log)
        return unless block
      end
      keys << Exception if keys.empty?
      keys << NotFound if keys.include?(404)
      action = compile_method("ERROR #{keys.join(", ")}", block)
      keys.each { |key| (@errors[key] ||= []) << ErrorHandler.new(key:, action:, owner: self, source_location: block.source_location) }
    end

    def not_found(&) = error(404, &)
    def errors = @errors
    def error_statuses = @error_statuses

    # What `error(..., status:, log:)` declared here for +klass+ itself.
    def error_status(klass) = @error_statuses[klass]

    # -- Conditions -----------------------------------------------------------------------------------------------

    # With a name, defines a route option: `condition(:numeric_id) { |_| params[:id].match?(/\A\d+\z/) }` makes
    # `get "/movie/:id", numeric_id: true` match only when the block doesn't return false, so another route can answer
    # /movie/top-rated. The block runs in the request's scope. An app's conditions can be used by its controllers'
    # routes. (To turn a request away rather than choose a route, define a guard.)
    #
    # Without a name, adds the block as a condition of the next route defined, as Sinatra's `condition` does. This
    # is how Sinatra-style condition methods work: a class method calling `condition { ... }`, used as a route option.
    def condition(name = nil, &block)
      ensure_definable!
      if name
        @conditions[name.to_sym] = compile_method("condition #{name}", block)
      else
        @pending_conditions << Condition.new(name: nil, check: compile_method("condition", block), args: [].freeze)
      end
    end

    # -- Guards ---------------------------------------------------------------------------------------------------

    # Defines a route option checked once the route has matched and the request's before filters have run, right
    # before the route's body: `guard(:privilege) { |level| halt 401 unless current_user&.level.to_i >= level }` makes
    # `get "/x", privilege: 2` turn away anyone below level 2. The block runs in the request's scope, and turns the
    # request away by raising or halting; what it returns is ignored. Unlike a condition, it doesn't decide which route
    # answers, so it sees what filters set, and it runs for each route the request reaches, one passed to included.
    # +values+, if given, are the values the option takes: any other raises when the app is finalized. A route's
    # guards run in the order they were defined, whatever order the route gives them in, so the app decides which
    # comes first (a hidden page's 404 before a 401). An app's guards can be used by its controllers' routes.
    def guard(name, values: nil, &block)
      ensure_definable!
      raise ArgumentError, "guard #{name} needs a block" unless block

      name = name.to_sym
      @guards[name] = GuardDefinition.new(
        check: compile_method("guard #{name}", block), values: values&.dup&.freeze, position: DSL.next_guard_position
      )
    end

    # -- Settings -------------------------------------------------------------------------------------------------

    # Sets a setting, readable as `settings.name` (and `name?`). A Proc value is called each time it's read, and
    # setting a Hash merges into a Hash already set, as in Sinatra.
    def set(option, value = (not_set = true), ignore_setter = false, &block)
      raise ArgumentError, "set takes a value or a block, not both" if block && !not_set

      if block
        value = block
        not_set = false
      end

      if not_set
        raise ArgumentError, "set takes an option and a value, or a Hash" unless option.respond_to?(:each)

        option.each { |key, val| set(key, val) }
        return self
      end

      return __send__("#{option}=", value) if respond_to?("#{option}=") && !ignore_setter
      if respond_to?(option) && !setting?(option)
        raise ArgumentError, "#{option} is a method of #{self}, not a setting; choose another name"
      end

      warn_ignored_setting(option)
      (@setting_names ||= []) << option.to_sym
      setter = ->(val) { set(option, val, true) }
      setter = ->(val) { set(option, val.is_a?(Hash) ? value.merge(val) : val, true) } if value.is_a?(Hash)

      singleton_class.class_exec do
        define_method("#{option}=", &setter)
        value.is_a?(Proc) ? define_method(option, &value) : define_method(option) { value }
        define_method("#{option}?") { !!__send__(option) } unless method_defined?("#{option}?")
      end
      self
    end

    # Whether +name+ was defined with `set`, here or in a superclass.
    def setting?(name)
      ancestors.any? { it.is_a?(Class) && it.instance_variable_get(:@setting_names)&.include?(name.to_sym) }
    end

    def enable(*options) = options.each { set(it, true) }
    def disable(*options) = options.each { set(it, false) }

    # Settings are read from the class: `settings.json_encoder`.
    def settings = self

    def development? = settings.environment == :development
    def production? = settings.environment == :production
    def test? = settings.environment == :test

    # Runs the block now if the app's environment is one of +envs+ (or if none are given).
    def configure(*envs)
      yield(self) if envs.empty? || envs.include?(settings.environment.to_sym)
    end

    # Registers a media type for an extension in Rack's registry (shared by every app), or looks one up.
    def mime_type(type, value = nil)
      return Negotiation.mime_type(type) unless value

      type = ".#{type}" unless type.to_s.start_with?(".")
      if Rack::Mime::MIME_TYPES.frozen?
        raise FrozenError, "Rack's media types are frozen (by App.ractorize! or rack/ractorize); register #{type} before"
      end

      Rack::Mime::MIME_TYPES[type] = value
    end

    # Every media type +type+ names, as Sinatra::Base.mime_types: `mime_types(:json)` is `["application/json"]`.
    def mime_types(type) = Negotiation.mime_types(type)

    # -- Helpers, extensions, middleware --------------------------------------------------------------------------

    # Adds methods to routes, filters, and templates: the block's methods, and the given modules'. An app's helpers
    # are global: its controllers have them too. A controller's are its own (unless the app turns off
    # helper_isolation).
    def helpers(*modules, &block)
      helpers_module.module_eval(&block) if block
      helpers_module.include(*modules) if modules.any?
    end

    # The module holding this class's helpers, included in it (a controller's once it's mounted, after the app's).
    def helpers_module
      @helpers_module ||= Module.new.tap do |mod|
        owner = self
        mod.extend(HelpersModule)
        mod.define_singleton_method(:inspect) { "#{owner}::Helpers" }
        include(mod) if include_helpers_module?
      end
    end

    # Whether helpers_module is included as soon as it's made.
    def include_helpers_module? = true

    # What a helpers module does besides hold methods. In Sinatra, `helpers` includes modules into the app class
    # itself, so one that also adds class methods to whatever includes it (ActiveSupport::Concern's ClassMethods, as
    # ActionView's SanitizeHelper has, or `def self.included(base) = base.extend(...)`) gives them to the app. Here they
    # land on the helpers module, which passes them on to the classes, and helpers modules, that include it.
    #
    # A Concern that comes in inside another module gets there too, whatever the order modules are included in.
    # Concern extends only the module it's first included in: ActionView's FormOptionsHelper, a plain module, includes
    # TextHelper (and so SanitizeHelper), so SanitizeHelper's ClassMethods extend FormOptionsHelper, and a class that
    # includes FormOptionsHelper before another module that brings SanitizeHelper never gets them (strip_tags then
    # can't find self.class.full_sanitizer).
    module HelpersModule
      def extend(*modules)
        modules -= singleton_class.ancestors
        return self if modules.empty?

        super
        class_extensions.concat(modules)
        includers.each { it.extend(*modules) }
        self
      end

      def include(*modules)
        super
        class_methods = modules.flat_map { HelpersModule.concern_class_methods(it) }.uniq
        extend(*class_methods) unless class_methods.empty?
        self
      end

      # The ClassMethods of the ActiveSupport::Concerns among +mod+'s ancestors.
      def self.concern_class_methods(mod)
        return [] unless defined?(::ActiveSupport::Concern)

        mod.ancestors.filter_map do |ancestor|
          ancestor::ClassMethods if ancestor.is_a?(::ActiveSupport::Concern) && ancestor.const_defined?(:ClassMethods, false)
        end
      end

      def included(base)
        super
        includers << base
        base.extend(*class_extensions) unless class_extensions.empty?
      end

      private

      def class_extensions = @class_extensions ||= []
      def includers = @includers ||= []
    end

    # Registers a Sinatra-style extension: a module extending the app, with an optional `registered(app)` hook. A
    # Controller class is mounted instead, so `register MovieController` keeps working.
    def register(*extensions, &block)
      extensions << Module.new(&block) if block
      extensions.each do |extension|
        next mount(extension) if extension.is_a?(Class) && extension < Controller
        @extensions << extension
        extend(extension)
        extension.registered(self) if extension.respond_to?(:registered)
      end
    end

    def extensions = @extensions

    # Reprised::App closes definitions once it's finalized.
    def finalized? = false

    # Wraps the app in Rack middleware, outermost first.
    def use(middleware, *args, **options, &block)
      ensure_definable!
      @middleware << [middleware, args, options, block]
    end

    def middleware = @middleware

    # -- Finalizing -----------------------------------------------------------------------------------------------

    # Compiles a route's or filter's options into conditions, looking for named conditions in this class and then in
    # +app+, so a controller's routes can use the app's. Called when the app is finalized.
    def compile_conditions(options, app)
      options.filter_map do |name, args|
        args = Array(args)
        if find_guard(name) || app.find_guard(name)
          raise ArgumentError, "#{name}: is a guard, which only a route can take (#{self})"
        elsif name == :provides
          Condition.new(name:, check: Controller.instance_method(:provides?), args: [args.flat_map { Negotiation.mime_types(it) }.freeze].freeze)
        elsif (method = find_condition(name) || app.find_condition(name))
          Condition.new(name:, check: method, args: args.freeze)
        elsif (definer = [self, app].find { it.respond_to?(name) })
          # A Sinatra-style condition method, which adds a condition with `condition { ... }`.
          definer.__send__(name, *args)
          definer.take_pending_conditions
        else
          raise ArgumentError, "unknown route option #{name.inspect} (#{self})"
        end
      end.flatten.freeze
    end

    # Splits a route's options into its guards, compiled and in the order they were defined, and the options left,
    # which are its conditions. Looks for guards in this class and then in +app+, as compile_conditions does. Called
    # when the app is finalized.
    def compile_guards(options, app, route)
      definitions = options.each_key.filter_map do |name|
        definition = find_guard(name) || app.find_guard(name)
        [name, definition] if definition
      end
      return [NO_GUARDS, options] if definitions.empty?

      guards = definitions.sort_by { |_, definition| definition.position }.map do |name, definition|
        value = options[name]
        if definition.values && !definition.values.include?(value)
          raise ArgumentError,
            "#{name}: takes one of #{definition.values.map(&:inspect).join(", ")}, not #{value.inspect} (#{route})"
        end

        Guard.new(name:, check: definition.check, args: [value].freeze)
      end

      [guards.freeze, options.except(*definitions.map(&:first))]
    end

    def take_pending_conditions = @pending_conditions.empty? ? NO_CONDITIONS : @pending_conditions.slice!(0..).freeze

    def find_condition(name)
      ancestors.each do |ancestor|
        conditions = ancestor.instance_variable_get(:@conditions) if ancestor.is_a?(Class)
        return conditions[name] if conditions&.key?(name)
      end
      nil
    end

    # The GuardDefinition for +name+, from this class or the nearest ancestor that defines it, or nil.
    def find_guard(name)
      ancestors.each do |ancestor|
        guards = ancestor.instance_variable_get(:@guards) if ancestor.is_a?(Class)
        return guards[name] if guards&.key?(name)
      end
      nil
    end

    private

    # +source_location+ is where the route is defined: its block's, unless the block is one Reprised wraps it in.
    def add_route(verb, path, options, block, head: false, source_location: block&.source_location, websocket: false)
      ensure_definable!
      raise ArgumentError, "#{verb} #{path} needs a block" unless block

      # An option given as nil isn't given, so a route can leave out one of route_defaults' (`flag: nil`).
      options = @route_defaults.merge(options).compact
      timeout = options.delete(:timeout)
      csrf = options.delete(:csrf)
      raise ArgumentError, "csrf: takes false or :token, not #{csrf.inspect}" unless CSRF::ROUTE_OPTIONS.include?(csrf)

      format = options.delete(:format)
      format = format.to_sym if format.is_a?(String)
      unless format.nil? || ROUTE_FORMATS.include?(format)
        raise ArgumentError, "format: takes #{ROUTE_FORMATS.map(&:inspect).join(", ")}, not #{format.inspect}"
      end
      if format
        if options.key?(:provides)
          raise ArgumentError, "#{verb} #{path}: format: #{format.inspect} provides it, so it can't take provides: too"
        end

        options[:provides] = format
      end

      route = Route.new(
        verb:, path:, options: options.empty? ? NO_OPTIONS : options.freeze, conditions: take_pending_conditions,
        guards: NO_GUARDS, action: compile_method("#{verb} #{path}", block), timeout:, owner: self, source_location:,
        head:, csrf:, websocket:, format:
      )
      definitions(:routes) << route
      route
    end

    def add_filter(type, path, options, block)
      ensure_definable!
      raise ArgumentError, "#{type} filter needs a block" unless block

      options = options.dup
      overlap = options.delete(:overlap)
      raise ArgumentError, "overlap: takes :ok, not #{overlap.inspect}" unless overlap.nil? || overlap == :ok

      @definitions[type] << Filter.new(
        type:, path:, options: options.empty? ? NO_OPTIONS : options.freeze, conditions: take_pending_conditions,
        action: compile_method("#{type.upcase} #{path || "*"}", block), owner: self, source_location: block.source_location,
        overlap: !overlap.nil?
      )
    end

    def declare_error_status(keys, status, log)
      unless !keys.empty? && keys.all? { it.is_a?(Class) && it <= Exception }
        raise ArgumentError, "error's status: and log: are for exception classes, not #{keys.inspect}"
      end
      unless status.nil? || (status.is_a?(Integer) && status.between?(400, 599))
        raise ArgumentError, "error's status: takes 400-599, not #{status.inspect}"
      end

      declared = ErrorStatus.new(status:, log: log ? true : false)
      keys.each { @error_statuses[it] = declared }
    end

    # Compiles a block into an UnboundMethod, so it runs as a real method of the request scope, which is faster than
    # instance_exec. (Backtraces still show the block's own label, as in Sinatra.) An app compiles into its helpers
    # module, so its routes, filters, and handlers can also run in its controllers' scopes.
    #
    # The block is remembered, so App.ractorize! can compile the method again from a shareable copy of it.
    def compile_method(name, block)
      target = compile_target
      target.define_method(name, &block)
      method = target.instance_method(name)
      target.remove_method(name)
      DSL.compiled_blocks[method] = block
      method
    end

    def compile_target = self

    def ensure_definable!
      raise FrozenError, "#{self} is finalized; define routes, filters, and handlers before the first request" if finalized?
    end

    def warn_ignored_setting(option)
      return unless IGNORED_SETTINGS.include?(option.to_sym) && !(@warned_settings ||= []).include?(option)

      @warned_settings << option
      Kernel.warn("Reprised: `set :#{option}` has no effect; use Rack middleware in config.ru instead", uplevel: 3)
    end
  end
end
