require 'spec_helper'
require 'digest/md5'

# Ruby 2.4 defines URI.encode as URI.escape, which calls DEFAULT_PARSER.escape
# (lib/uri/common.rb). Ruby 3 removed that alias. The handler percent-encodes
# tracker query values with it, so define the same alias when it is missing.
unless URI.respond_to?(:encode)
  def URI.encode(*args)
    URI::DEFAULT_PARSER.escape(*args)
  end
end

# Paired.extended and Delimited.extended install campaign, material, affiliate,
# reference, and (for paired links) redirect readers with define_method on the
# shared module. These examples fail while those readers keep the latest
# request's query values. They pass once each parameters object closes over
# the query values from the request that created it.
RSpec.describe 'affiliate tracking request isolation' do
  let(:app) { ->(_env) { [200, { 'Content-Type' => 'text/plain' }, ['app']] } }
  let(:middleware) { Rack::TradeTracker.new(app, domain: 'shop.example', path: '/track') }

  let(:shopper_paired) do
    {
      'campaignID' => 'shopper-campaign',
      'materialID' => 'shopper-material',
      'affiliateID' => 'shopper-affiliate',
      'reference' => 'shopper-reference',
      'redirectURL' => 'https://shopper.example/product'
    }
  end
  let(:attacker_paired) do
    {
      'campaignID' => 'attacker-campaign',
      'materialID' => 'attacker-material',
      'affiliateID' => 'attacker-affiliate',
      'reference' => 'attacker-reference',
      'redirectURL' => 'https://attacker.example/landing'
    }
  end
  let(:shopper_delimited) do
    {
      'tt' => 'shoppercamp_shoppermat_shopperaff_shopperref',
      'r' => 'https://shopper.example/product'
    }
  end
  let(:attacker_delimited) do
    {
      'tt' => 'attackercamp_attackermat_attackeraff_attackerref',
      'r' => 'https://attacker.example/landing'
    }
  end

  def env_for_params(params)
    env = env_for('http://shop.example/track')
    env['QUERY_STRING'] = URI.encode_www_form(params)
    env
  end

  def header(headers, name)
    headers[name] || headers[name.downcase]
  end

  def tracker_query(headers)
    location = header(headers, 'Location')
    query = URI(location).query.to_s
    query.split('&').map { |pair| pair.split('=', 2) }.to_h
  end

  def cookie_name_and_parts(headers)
    raw = header(headers, 'Set-Cookie')
    pair = raw.to_s.split(';', 2).first
    name, value = pair.split('=', 2)
    [name, URI.decode_www_form_component(value.to_s).split('::')]
  end

  def expect_tracker_response(response, expected)
    status, headers, _body = response
    expect(status).to eq(301)

    query = tracker_query(headers)
    expect(URI(header(headers, 'Location')).host).to eq('tc.tradetracker.net')
    expect(query['c']).to eq(expected[:campaign_id])
    expect(query['m']).to eq(expected[:material_id])
    expect(query['a']).to eq(expected[:affiliate_id])
    expect(query['r']).to eq(expected[:reference])
    expect(query['u']).to eq(expected[:redirect_url])

    name, parts = cookie_name_and_parts(headers)
    material, affiliate, reference, checksum, _timestamp = parts
    expect(name).to eq("TT2_#{expected[:campaign_id]}")
    expect(material).to eq(expected[:material_id])
    expect(affiliate).to eq(expected[:affiliate_id])
    expect(reference).to eq(expected[:reference])
    source = "CHK_#{expected[:campaign_id]}::#{expected[:material_id]}::#{expected[:affiliate_id]}::#{expected[:reference]}"
    expect(checksum).to eq(Digest::MD5.hexdigest(source))
    expect(header(headers, 'Set-Cookie')).to include('domain=.shop.example')
  end

  # Hold the first request inside the real extended hook until the other
  # request has finished defining the shared readers, then let the first
  # request build its redirect and cookie.
  def with_second_writer(mod, second_role)
    first_done = Queue.new
    second_done = Queue.new
    singleton = mod.singleton_class
    installed = false
    singleton.class_eval do
      alias_method :__isolation_original_extended, :extended
      define_method(:extended) do |base|
        role = Thread.current[:tt_role]
        if role == second_role
          first_done.pop
          begin
            __isolation_original_extended(base)
          ensure
            second_done << :ready
          end
        elsif role
          begin
            __isolation_original_extended(base)
          ensure
            first_done << :ready
          end
          second_done.pop
        else
          __isolation_original_extended(base)
        end
      end
    end
    installed = true
    yield
  ensure
    if installed
      singleton.class_eval do
        alias_method :extended, :__isolation_original_extended
        remove_method :__isolation_original_extended
      end
    end
  end

  def call_both(shopper_params, attacker_params)
    responses = {}
    roles = { shopper: shopper_params, attacker: attacker_params }
    threads = roles.map do |role, params|
      Thread.new do
        Thread.current[:tt_role] = role
        responses[role] = middleware.call(env_for_params(params))
      end
    end
    watchdog = Thread.new do
      sleep 5
      threads.each { |thread| thread.raise('isolation barrier timed out') if thread.alive? }
    end
    threads.each(&:join)
    watchdog.kill
    responses
  end

  describe 'paired links' do
    it 'keeps each parameters object bound to the query that created it' do
      shopper = Rack::TradeTracker::Parameters.new(shopper_paired)
      attacker = Rack::TradeTracker::Parameters.new(attacker_paired)

      aggregate_failures do
        expect(shopper.campaign_id).to eq('shopper-campaign')
        expect(shopper.material_id).to eq('shopper-material')
        expect(shopper.affiliate_id).to eq('shopper-affiliate')
        expect(shopper.reference).to eq('shopper-reference')
        expect(shopper.redirect_url).to eq('https://shopper.example/product')
        expect(shopper.to_hash).to eq(
          campaign_id: 'shopper-campaign',
          material_id: 'shopper-material',
          affiliate_id: 'shopper-affiliate',
          reference: 'shopper-reference',
          redirect_url: 'https://shopper.example/product'
        )

        expect(attacker.campaign_id).to eq('attacker-campaign')
        expect(attacker.material_id).to eq('attacker-material')
        expect(attacker.affiliate_id).to eq('attacker-affiliate')
        expect(attacker.reference).to eq('attacker-reference')
        expect(attacker.redirect_url).to eq('https://attacker.example/landing')
      end
    end

    it 'keeps the shopper cookie and tracker destination when another request extends Paired before the shopper reads' do
      responses = nil
      with_second_writer(Rack::TradeTracker::Parameters::Paired, :attacker) do
        responses = call_both(shopper_paired, attacker_paired)
      end

      aggregate_failures do
        expect_tracker_response(responses[:shopper], {
          campaign_id: 'shopper-campaign',
          material_id: 'shopper-material',
          affiliate_id: 'shopper-affiliate',
          reference: 'shopper-reference',
          redirect_url: 'https://shopper.example/product'
        })
        expect_tracker_response(responses[:attacker], {
          campaign_id: 'attacker-campaign',
          material_id: 'attacker-material',
          affiliate_id: 'attacker-affiliate',
          reference: 'attacker-reference',
          redirect_url: 'https://attacker.example/landing'
        })
      end
    end

    it 'keeps the attacker response free of the shopper parameters when the shopper request extends Paired before the attacker reads' do
      responses = nil
      with_second_writer(Rack::TradeTracker::Parameters::Paired, :shopper) do
        responses = call_both(shopper_paired, attacker_paired)
      end

      aggregate_failures do
        expect_tracker_response(responses[:attacker], {
          campaign_id: 'attacker-campaign',
          material_id: 'attacker-material',
          affiliate_id: 'attacker-affiliate',
          reference: 'attacker-reference',
          redirect_url: 'https://attacker.example/landing'
        })
        expect_tracker_response(responses[:shopper], {
          campaign_id: 'shopper-campaign',
          material_id: 'shopper-material',
          affiliate_id: 'shopper-affiliate',
          reference: 'shopper-reference',
          redirect_url: 'https://shopper.example/product'
        })
      end
    end
  end

  describe 'delimited links' do
    it 'keeps each parameters object bound to the tt values that created it' do
      shopper = Rack::TradeTracker::Parameters.new(shopper_delimited)
      attacker = Rack::TradeTracker::Parameters.new(attacker_delimited)

      aggregate_failures do
        expect(shopper.campaign_id).to eq('shoppercamp')
        expect(shopper.material_id).to eq('shoppermat')
        expect(shopper.affiliate_id).to eq('shopperaff')
        expect(shopper.reference).to eq('shopperref')
        expect(shopper.redirect_url).to eq('https://shopper.example/product')

        expect(attacker.campaign_id).to eq('attackercamp')
        expect(attacker.material_id).to eq('attackermat')
        expect(attacker.affiliate_id).to eq('attackeraff')
        expect(attacker.reference).to eq('attackerref')
        expect(attacker.redirect_url).to eq('https://attacker.example/landing')
      end
    end

    it 'keeps the shopper cookie and tracker query when another request extends Delimited before the shopper reads' do
      responses = nil
      with_second_writer(Rack::TradeTracker::Parameters::Delimited, :attacker) do
        responses = call_both(shopper_delimited, attacker_delimited)
      end

      aggregate_failures do
        expect_tracker_response(responses[:shopper], {
          campaign_id: 'shoppercamp',
          material_id: 'shoppermat',
          affiliate_id: 'shopperaff',
          reference: 'shopperref',
          redirect_url: 'https://shopper.example/product'
        })
        expect_tracker_response(responses[:attacker], {
          campaign_id: 'attackercamp',
          material_id: 'attackermat',
          affiliate_id: 'attackeraff',
          reference: 'attackerref',
          redirect_url: 'https://attacker.example/landing'
        })
      end
    end

    it 'keeps the attacker response free of the shopper tt values when the shopper request extends Delimited before the attacker reads' do
      responses = nil
      with_second_writer(Rack::TradeTracker::Parameters::Delimited, :shopper) do
        responses = call_both(shopper_delimited, attacker_delimited)
      end

      aggregate_failures do
        expect_tracker_response(responses[:attacker], {
          campaign_id: 'attackercamp',
          material_id: 'attackermat',
          affiliate_id: 'attackeraff',
          reference: 'attackerref',
          redirect_url: 'https://attacker.example/landing'
        })
        expect_tracker_response(responses[:shopper], {
          campaign_id: 'shoppercamp',
          material_id: 'shoppermat',
          affiliate_id: 'shopperaff',
          reference: 'shopperref',
          redirect_url: 'https://shopper.example/product'
        })
      end
    end
  end
end
