require 'spec_helper'
require 'digest'
require 'timeout'

# Cookie#checksum calls Digest::MD5. Load the stdlib it uses so a request can
# finish the redirect and Set-Cookie that this middleware is built to return.
require 'digest/md5'

RSpec.describe 'TradeTracker parameter isolation' do
  let(:app) { ->(_env) { [200, { 'Content-Type' => 'text/plain' }, ['app']] } }
  let(:middleware) { Rack::TradeTracker.new(app, domain: 'shop.example', path: '/path') }

  let(:shopper) do
    {
      campaign_id: 'shopCamp',
      material_id: 'shopMat',
      affiliate_id: 'shopAff',
      reference: 'shopRef',
      redirect_url: 'shopDest'
    }
  end

  let(:attacker) do
    {
      campaign_id: 'atkCamp',
      material_id: 'atkMat',
      affiliate_id: 'atkAff',
      reference: 'atkRef',
      redirect_url: 'atkDest'
    }
  end

  describe 'delimited tt links' do
    it 'keeps each request\'s campaign, material, affiliate, reference, and destination when another tt request replaces readers before they are read' do
      shopper_paused, attacker_during_shopper = interleaved_tracking_responses(
        delimited_query(shopper),
        delimited_query(attacker)
      )
      attacker_paused, shopper_during_attacker = interleaved_tracking_responses(
        delimited_query(attacker),
        delimited_query(shopper)
      )

      expect(observed_tracking(shopper_paused, attacker_during_shopper, attacker_paused, shopper_during_attacker)).to eq(
        shopper_paused: expected_tracking(shopper),
        other_request: expected_tracking(attacker),
        attacker_paused: expected_tracking(attacker),
        other_request_while_attacker_paused: expected_tracking(shopper)
      )
    end

    it 'keeps a parameters object and the cookie built from it on that object\'s tt values after another delimited request is parsed' do
      shopper_parameters = Rack::TradeTracker::Parameters.new(
        'tt' => tt_value(shopper),
        'r' => shopper[:redirect_url]
      )
      attacker_parameters = Rack::TradeTracker::Parameters.new(
        'tt' => tt_value(attacker),
        'r' => attacker[:redirect_url]
      )

      expect(fields(shopper_parameters)).to eq(shopper)
      expect(fields(attacker_parameters)).to eq(attacker)

      cookie = Rack::TradeTracker::Cookie.new('shop.example', shopper_parameters)
      material, affiliate, reference, checksum, _timestamp = cookie.value.split('::', 5)

      expect(cookie.name).to eq("TT2_#{shopper[:campaign_id]}")
      expect(material).to eq(shopper[:material_id])
      expect(affiliate).to eq(shopper[:affiliate_id])
      expect(reference).to eq(shopper[:reference])
      expect(checksum).to eq(checksum_for(shopper))
    end
  end

  describe 'paired campaignID links' do
    it 'keeps each request\'s campaign, material, affiliate, reference, and redirect when another paired request replaces readers before they are read' do
      shopper_paused, attacker_during_shopper = interleaved_tracking_responses(
        paired_query(shopper),
        paired_query(attacker)
      )
      attacker_paused, shopper_during_attacker = interleaved_tracking_responses(
        paired_query(attacker),
        paired_query(shopper)
      )

      expect(observed_tracking(shopper_paused, attacker_during_shopper, attacker_paused, shopper_during_attacker)).to eq(
        shopper_paused: expected_tracking(shopper),
        other_request: expected_tracking(attacker),
        attacker_paused: expected_tracking(attacker),
        other_request_while_attacker_paused: expected_tracking(shopper)
      )
    end

    it 'keeps a parameters object on that object\'s paired values after another paired request is parsed' do
      shopper_parameters = Rack::TradeTracker::Parameters.new(paired_params(shopper))
      attacker_parameters = Rack::TradeTracker::Parameters.new(paired_params(attacker))

      expect(fields(shopper_parameters)).to eq(shopper)
      expect(fields(attacker_parameters)).to eq(attacker)
    end
  end

  def interleaved_tracking_responses(victim_query, other_query)
    ready = Queue.new
    release = Queue.new
    victim_response = nil
    other_response = nil

    victim = Thread.new do
      paused = false
      trace = TracePoint.new(:call) do |tp|
        next unless Thread.current[:pause_tracking_readers]
        next if paused
        next unless tp.method_id == :campaign_id
        next unless tp.self.is_a?(Rack::TradeTracker::Parameters)

        paused = true
        ready << true
        release.pop
      end

      Thread.current[:pause_tracking_readers] = true
      trace.enable
      begin
        victim_response = middleware.call(env_for("http://www.example.com/path?#{victim_query}"))
      ensure
        trace.disable
        Thread.current[:pause_tracking_readers] = false
        ready << false unless paused
      end
    end

    Timeout.timeout(5) do
      started = ready.pop
      raise 'tracking readers were not called' unless started
    end

    other_response = middleware.call(env_for("http://www.example.com/path?#{other_query}"))
    release << true
    victim.join

    [victim_response, other_response]
  end

  def observed_tracking(shopper_paused, attacker_during_shopper, attacker_paused, shopper_during_attacker)
    {
      shopper_paused: tracking(shopper_paused),
      other_request: tracking(attacker_during_shopper),
      attacker_paused: tracking(attacker_paused),
      other_request_while_attacker_paused: tracking(shopper_during_attacker)
    }
  end

  def expected_tracking(values)
    {
      query: values,
      cookie: values.reject { |key, _| key == :redirect_url },
      checksum: checksum_for(values)
    }
  end

  def tracking(response)
    status, headers, _body = response
    expect(status).to eq(301)

    query = Rack::Utils.parse_query(URI(headers['Location']).query)
    set_cookie = headers['set-cookie'] || headers['Set-Cookie']
    name, rest = set_cookie.split('=', 2)
    raw_value = Rack::Utils.unescape(rest.split(';', 2).first)
    material, affiliate, reference, checksum, _timestamp = raw_value.split('::', 5)

    {
      query: {
        campaign_id: utf8(query['c']),
        material_id: utf8(query['m']),
        affiliate_id: utf8(query['a']),
        reference: utf8(query['r']),
        redirect_url: utf8(query['u'])
      },
      cookie: {
        campaign_id: utf8(name.sub(/\ATT2_/, '')),
        material_id: utf8(material),
        affiliate_id: utf8(affiliate),
        reference: utf8(reference)
      },
      checksum: utf8(checksum)
    }
  end

  def utf8(value)
    value.to_s.dup.force_encoding('UTF-8')
  end

  def fields(parameters)
    {
      campaign_id: parameters.campaign_id,
      material_id: parameters.material_id,
      affiliate_id: parameters.affiliate_id,
      reference: parameters.reference,
      redirect_url: parameters.redirect_url
    }
  end

  def checksum_for(values)
    source = "CHK_#{values[:campaign_id]}::#{values[:material_id]}::#{values[:affiliate_id]}::#{values[:reference]}"
    Digest::MD5.hexdigest(source)
  end

  def tt_value(values)
    [values[:campaign_id], values[:material_id], values[:affiliate_id], values[:reference]].join('_')
  end

  def delimited_query(values)
    Rack::Utils.build_query('tt' => tt_value(values), 'r' => values[:redirect_url])
  end

  def paired_params(values)
    {
      'campaignID' => values[:campaign_id],
      'materialID' => values[:material_id],
      'affiliateID' => values[:affiliate_id],
      'reference' => values[:reference],
      'redirectURL' => values[:redirect_url]
    }
  end

  def paired_query(values)
    Rack::Utils.build_query(paired_params(values))
  end
end
