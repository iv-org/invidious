# Instance-wide visibility of the descriptions of YouTube videos, channels
# and playlists (`descriptions_enabled`, see `config/config.example.yml`).
#
# When `descriptions_enabled` is false, the server doesn't send these
# descriptions (nor the links they contain) to anyone but the instance
# administrators. Every place that sends one asks `.visible?` and sends an
# empty description instead (API and feed fields are kept, empty). The
# decision is made for each request, from the authenticated user of that
# request: nothing is removed from the shared (cached) objects, and nothing
# a non-administrator sends (preferences, cookies, parameters) is read.
#
# Only descriptions are concerned: titles, comments, community posts,
# chapters, keywords and playlists created on this instance are unchanged.
# It is independent of `Invidious::RestrictedMode`.
module Invidious::Descriptions
  extend self

  # Whether the descriptions are sent to *user* (nil: anonymous)
  def visible_to?(user : Invidious::User?, config : Config = CONFIG) : Bool
    return true if config.descriptions_enabled
    return Invidious::RestrictedMode.admin?(user, config)
  end

  # Whether the descriptions are sent in response to the request *env*
  def visible?(env : HTTP::Server::Context) : Bool
    return true if CONFIG.descriptions_enabled
    return visible_to?(env.get?("user").try &.as(Invidious::User))
  end

  # Whether the descriptions are sent in response to the request handled
  # by the current fiber (see `RequestHandler`). Used by the serializers
  # that don't have the request at hand.
  #
  # Fails closed: outside of a request (e.g. in a fiber spawned by a route
  # or a background job), they are only sent when `descriptions_enabled`
  # is true.
  def visible? : Bool
    return true if CONFIG.descriptions_enabled
    env = Fiber.current.invidious_request
    return false if env.nil?
    return visible?(env)
  end

  # The *description* (text or HTML) if the descriptions are sent in
  # response to the current request, an empty string otherwise
  def filter(description : String) : String
    return visible? ? description : ""
  end

  # Removes the descriptions of a YouTube RSS feed (`media:description`)
  # that is passed through, when they aren't sent in response to the
  # current request. The elements are kept, empty.
  def filter_feed!(document : XML::Node) : XML::Node
    return document if visible?
    document.xpath_nodes(%q(//*[local-name()="description" and namespace-uri()="http://search.yahoo.com/mrss/"])).each do |node|
      node.content = ""
    end
    return document
  end

  # Makes the request *context* available to `.visible?` while the block
  # runs (in the current fiber only)
  def within_request(context : HTTP::Server::Context, &)
    previous = Fiber.current.invidious_request
    Fiber.current.invidious_request = context
    begin
      yield
    ensure
      Fiber.current.invidious_request = previous
    end
  end

  # Makes the request being handled available to `.visible?`, for the
  # duration of the request only
  class RequestHandler
    include HTTP::Handler

    def call(context : HTTP::Server::Context)
      Invidious::Descriptions.within_request(context) { call_next(context) }
    end
  end
end

class Fiber
  # The request handled by this fiber, set by
  # `Invidious::Descriptions::RequestHandler` (request scoped)
  property invidious_request : HTTP::Server::Context? = nil
end
