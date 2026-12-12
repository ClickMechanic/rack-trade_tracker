require 'spec_helper'
require 'rack/etag'

# Rack::ETag is on the default Rails middleware stack and loads digest/md5
# when the stack is built. Cookie#checksum calls Digest::MD5 while building
# the trackback response; without that constant the middleware raises and
# returns no redirect. Loading ETag here follows that deployed path.
Rack::ETag

RSpec.describe 'Trade Tracker trackback redirect' do
  let(:downstream) { ->(_env) { [200, { 'Content-Type' => 'text/plain' }, ['downstream']] } }
  let(:middleware) { Rack::TradeTracker.new(downstream, domain: 'shop.example', path: '/trade_tracker') }

  let(:campaign_id) { 'camp1' }
  let(:material_id) { 'mat9' }
  let(:affiliate_id) { 'aff42' }
  let(:reference) { 'order-88' }
  let(:destination) { 'https://shop.example/landing' }

  shared_examples 'an encrypted trackback redirect' do
    it 'sends the browser to the tracker over HTTPS with the tracking parameters' do
      status, headers, body = middleware.call(Rack::MockRequest.env_for(request_url))
      body.close if body.respond_to?(:close)

      expect(status).to eq(301)

      location = URI(headers['Location'])
      query = Rack::Utils.parse_query(location.query)

      expect(location.host).to eq('tc.tradetracker.net')
      expect(query['c']).to eq(campaign_id)
      expect(query['m']).to eq(material_id)
      expect(query['a']).to eq(affiliate_id)
      expect(query['r']).to eq(reference)
      expect(query['u']).to eq(destination)
      expect(location.scheme).to eq('https')
    end
  end

  context 'when a shopper opens the tracking path with paired parameters' do
    let(:request_url) do
      'https://shop.example/trade_tracker?' + Rack::Utils.build_query(
        'campaignID' => campaign_id,
        'materialID' => material_id,
        'affiliateID' => affiliate_id,
        'reference' => reference,
        'redirectURL' => destination
      )
    end

    include_examples 'an encrypted trackback redirect'

    it 'does not forward the tracking request to the downstream app' do
      expect(downstream).not_to receive(:call)
      _status, _headers, body = middleware.call(Rack::MockRequest.env_for(request_url))
      body.close if body.respond_to?(:close)
    end
  end

  context 'when a shopper opens the tracking path with a delimited tt parameter' do
    let(:request_url) do
      'https://shop.example/trade_tracker?' + Rack::Utils.build_query(
        'tt' => [campaign_id, material_id, affiliate_id, reference].join('_'),
        'r' => destination
      )
    end

    include_examples 'an encrypted trackback redirect'
  end
end
