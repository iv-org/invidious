module HTTP::Handler
  @@exclude_routes_tree = Radix::Tree(String).new

  macro exclude(paths, method = "GET")
      class_name = {{ @type.name }}
      method_downcase = {{ method.downcase }}
      class_name_method = "#{class_name}/#{method_downcase}"
      ({{ paths }}).each do |path|
        @@exclude_routes_tree.add class_name_method + path, '/' + method_downcase + path
      end
    end

  def exclude_match?(env : HTTP::Server::Context)
    @@exclude_routes_tree.find(radix_path(env.request.method, env.request.path)).found?
  end

  private def radix_path(method : String, path : String)
    "#{self.class}/#{method.downcase}#{path}"
  end
end

class Kemal::RouteHandler
  {% for method in %w[GET POST PUT HEAD DELETE PATCH OPTIONS] %}
    exclude ["/api/v1/*"], {{ method }}
  {% end %}

  # Processes the route if it's a match. Otherwise renders 404.
  private def process_request(context)
    raise Kemal::Exceptions::RouteNotFound.new(context) unless context.route_found?
    return if context.response.closed?
    content = context.route.handler.call(context)

    if !Kemal.config.error_handlers.empty? && Kemal.config.error_handlers.has_key?(context.response.status_code) && exclude_match?(context)
      raise Kemal::Exceptions::CustomException.new(context)
    end

    if context.request.method == "HEAD" && context.request.path.ends_with? ".jpg"
      context.response.headers["Content-Type"] = "image/jpeg"
    end

    context.response.print(content)
    context
  end
end

class Kemal::ExceptionHandler
  {% for method in %w[GET POST PUT HEAD DELETE PATCH OPTIONS] %}
    exclude ["/api/v1/*"], {{ method }}
  {% end %}

  private def call_exception_with_status_code(context : HTTP::Server::Context, exception : Exception, status_code : Int32)
    return if context.response.closed?

    # Invidious excludes the status code error handlers from running on the api routes
    # meaning that we are unable to redirect /api/v1/storyboards/sb/... to the right location
    # within a 404 handler. As a quick fix we'll match it here.
    #
    # For future reference this is also why the API will always return a 200 status code
    # even when a route could not be found.
    #
    # TODO: In the future there should be dedicated status code error handlers for the api.
    #
    if exclude_match?(context)
      if status_code == 404
        # Only necessary on Crystal versions >= 1.16.0
        {% if compare_versions(Crystal::VERSION, "1.16.0") >= 0 %}
          if HOST_URL.empty? && context.request.path.starts_with?("/api/v1/storyboards/sb")
            return context.redirect "#{context.request.path[19..]}?#{context.params.query}", status_code: 302
          end

          return
        {% end %}
      end

      return
    end

    if !Kemal.config.error_handlers.empty? && Kemal.config.error_handlers.has_key?(status_code)
      context.response.content_type = "text/html" unless context.response.headers.has_key?("Content-Type")
      context.response.status_code = status_code
      context.response.print Kemal.config.error_handlers[status_code].call(context, exception)
      context
    end
  end
end

class FilteredCompressHandler < HTTP::CompressHandler
  exclude ["/videoplayback", "/videoplayback/*", "/vi/*", "/sb/*", "/ggpht/*", "/api/v1/auth/notifications"]
  exclude ["/api/v1/auth/notifications", "/data_control"], "POST"
  # The SABR player's /proxy streams media, which doesn't compress, and must keep
  # the upstream Content-Length so that a truncated body can't look complete
  exclude ["/proxy", "/proxy/*"]
  exclude ["/proxy", "/proxy/*"], "POST"

  def call(context)
    return call_next context if exclude_match? context
    super
  end
end

class AuthHandler < Kemal::Handler
  {% for method in %w[GET POST PUT HEAD DELETE PATCH OPTIONS] %}
    only ["/api/v1/auth/*"], {{ method }}
  {% end %}

  def call(env)
    return call_next env unless only_match? env

    begin
      if token = env.request.headers["Authorization"]?
        token = JSON.parse(URI.decode_www_form(token.lchop("Bearer ")))
        session = URI.decode_www_form(token["session"].as_s)
        scopes, _, _ = Invidious::Helpers::Tokens.validate_request(token, session, env.request, HMAC_KEY, nil)

        if email = Invidious::Database::SessionIDs.select_email(session)
          user = Invidious::Database::Users.select!(email: email)
        end
      elsif sid = env.request.cookies["SID"]?.try &.value
        if sid.starts_with? "v1:"
          raise "Cannot use token as SID"
        end

        if email = Invidious::Database::SessionIDs.select_email(sid)
          user = Invidious::Database::Users.select!(email: email)
        end

        scopes = [":*"]
        session = sid
      end

      if !user
        raise "Request must be authenticated"
      end

      env.set "scopes", scopes
      env.set "user", user
      env.set "session", session

      call_next env
    rescue ex
      env.response.content_type = "application/json"

      error_message = {"error" => ex.message}.to_json
      env.response.status_code = 403
      env.response.print error_message
    end
  end
end

class APIHandler < Kemal::Handler
  {% for method in %w[GET POST PUT HEAD DELETE PATCH OPTIONS] %}
  only ["/api/v1/*"], {{ method }}
  {% end %}
  exclude ["/api/v1/auth/notifications"], "GET"
  exclude ["/api/v1/auth/notifications"], "POST"

  def call(env)
    env.response.headers["Access-Control-Allow-Origin"] = "*" if only_match?(env)
    call_next env
  end
end

class DisableAbusableAPIHandler < Kemal::Handler
  {% for method in %w[GET HEAD] %}
    # This endpoints make a video request to Invidious companion.
    {% for endpoint in %w[videos clips transcripts] %}
      only ["/api/v1/{{ endpoint.id }}/:id"], {{ method }}
    {% end %}
  {% end %}

  def call(env)
    return call_next env unless only_match?(env) && CONFIG.disable_abusable_api

    env.response.content_type = "application/json"
    env.response.status_code = 403
    message = {"error" => "This API endpoint has been disabled by the administrator."}.to_json
    env.response.print message
    env.response.close
    return
  end
end

class DenyFrame < Kemal::Handler
  exclude ["/embed/*"]

  def call(env)
    return call_next env if exclude_match? env

    env.response.headers["X-Frame-Options"] = "sameorigin"
    call_next env
  end
end
