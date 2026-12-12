require "crypto/bcrypt/password"

module Invidious::User::Users
  extend self
  # Materialized views may not be defined using bound parameters (`$1` as used elsewhere)
  MATERIALIZED_VIEW_SQL = ->(email : String) { "SELECT cv.* FROM channel_videos cv WHERE EXISTS (SELECT subscriptions FROM users u WHERE cv.ucid = ANY (u.subscriptions) AND u.email = E'#{email.gsub({'\'' => "\\'", '\\' => "\\\\"})}') ORDER BY published DESC" }

  def create_user(sid, email, password)
    password = Crypto::Bcrypt::Password.create(password, cost: 10)
    token = Base64.urlsafe_encode(Random::Secure.random_bytes(32))

    user = Invidious::User.new({
      updated:           Time.utc,
      notifications:     [] of String,
      subscriptions:     [] of String,
      email:             email,
      preferences:       Preferences.new(CONFIG.default_user_preferences.to_tuple),
      password:          password.to_s,
      token:             token,
      watched:           [] of String,
      feed_needs_update: true,
    })

    return user, sid
  end

  # Query (and its arguments) of the subscription feed. When *ucids* is
  # given (restricted mode), only the videos of these channels are selected,
  # before `LIMIT`/`OFFSET`, so that pages are full and the pagination
  # reflects the visible videos.
  def subscription_feed_query(view_name : String, *, latest_only : Bool, unseen_only : Bool,
                              watched : Array(String), limit : Int32, offset : Int32,
                              ucids : Array(String)? = nil) : Tuple(String, Array(Array(String) | Int32))
    args = [] of Array(String) | Int32
    conditions = [] of String

    if unseen_only
      # "unseen_only" isn't really correct here, more accurate would be "unwatched_only"
      args << watched
      conditions << "NOT id = ANY ($#{args.size}::text[])"
    end

    if ucids
      args << ucids
      conditions << "ucid = ANY ($#{args.size}::text[])"
    end

    where = conditions.empty? ? "" : " WHERE #{conditions.join(" AND ")}"

    if latest_only
      # Latest video from each channel
      return {"SELECT DISTINCT ON (ucid) * FROM #{view_name}#{where} ORDER BY ucid, published DESC", args}
    end

    args << limit << offset
    return {"SELECT * FROM #{view_name}#{where} ORDER BY published DESC LIMIT $#{args.size - 1} OFFSET $#{args.size}", args}
  end

  # *ucids*: restricted mode, see `.subscription_feed_query`
  def get_subscription_feed(user, max_results = 40, page = 1, ucids : Array(String)? = nil)
    limit = max_results.clamp(0, MAX_ITEMS_PER_PAGE)
    offset = (page - 1) * limit

    notifications = Invidious::Database::Users.select_notifications(user)
    view_name = "subscriptions_#{sha256(user.email)}"

    if user.preferences.notifications_only && !notifications.empty?
      # Only show notifications
      notifications = Invidious::Database::ChannelVideos.select(notifications)
      notifications = notifications.select { |v| ucids.includes?(v.ucid) } if ucids
      videos = [] of ChannelVideo

      notifications.sort_by!(&.published).reverse!

      case user.preferences.sort
      when "alphabetically"
        notifications.sort_by!(&.title)
      when "alphabetically - reverse"
        notifications.sort_by!(&.title).reverse!
      when "channel name"
        notifications.sort_by!(&.author)
      when "channel name - reverse"
        notifications.sort_by!(&.author).reverse!
      end
    else
      request, args = subscription_feed_query(view_name,
        latest_only: user.preferences.latest_only, unseen_only: user.preferences.unseen_only,
        watched: user.watched, limit: limit, offset: offset, ucids: ucids)
      videos = PG_DB.query_all(request, args: args, as: ChannelVideo)

      videos.sort_by!(&.published).reverse! if user.preferences.latest_only

      case user.preferences.sort
      when "published - reverse"
        videos.sort_by!(&.published)
      when "alphabetically"
        videos.sort_by!(&.title)
      when "alphabetically - reverse"
        videos.sort_by!(&.title).reverse!
      when "channel name"
        videos.sort_by!(&.author)
      when "channel name - reverse"
        videos.sort_by!(&.author).reverse!
      end

      notifications = Invidious::Database::Users.select_notifications(user)
      notifications = videos.select { |v| notifications.includes? v.id }
      videos = videos - notifications
    end

    return videos, notifications
  end
end
