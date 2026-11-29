# frozen_string_literal: true

require 'rspec'
require 'webmock/rspec'
require_relative '../app/services/data_sync_service'

# Countries sync: dr5hn mapping, and no crash when a source answers 200 with something that is not a list
# (REST Countries' deprecation body raised "no implicit conversion of String into Integer").
RSpec.describe DataSyncService do
  describe '.country_attributes' do
    it 'maps a dr5hn entry' do
      attrs = described_class.country_attributes(
        'iso2' => 'BR', 'iso3' => 'BRA', 'name' => 'Brazil', 'native' => 'Brasil', 'phonecode' => '55',
        'currency' => 'BRL', 'region' => 'Americas', 'subregion' => 'South America', 'emoji' => "\u{1F1E7}\u{1F1F7}"
      )
      expect(attrs).to include(code: 'BR', code3: 'BRA', name: 'Brazil', native_name: 'Brasil', phone_code: '+55',
                               currency: 'BRL', region: 'Americas', subregion: 'South America')
    end

    it 'normalises composite phone codes and falls back to the English name' do
      attrs = described_class.country_attributes('iso2' => 'as', 'name' => 'American Samoa', 'phonecode' => '1-684')
      expect(attrs).to include(code: 'AS', phone_code: '+1684', native_name: 'American Samoa')
      expect(described_class.country_attributes('iso2' => 'XX', 'name' => 'Nowhere', 'phonecode' => '')[:phone_code]).to eq('')
    end

    it 'skips entries without an alpha-2 code or that are not objects' do
      expect(described_class.country_attributes('iso2' => 'BRA')).to be_nil
      expect(described_class.country_attributes(%w[success false])).to be_nil
    end
  end

  describe '.sync_countries' do
    it 'does not raise when the source answers 200 with an object' do
      stub_request(:get, DataSyncService::COUNTRIES_JSON_URL)
        .to_return(status: 200, body: '{"success":false,"data":null,"errors":[{"code":"countries.version_deprecated"}]}')
      expect { described_class.sync_countries }.not_to raise_error
    end
  end

  describe '.sync_all' do
    it 'runs every step even when one fails' do
      ran = []
      DataSyncService::STEPS.each do |step|
        allow(described_class).to receive(step) do
          ran << step
          raise TypeError, 'boom' if step == :sync_countries
        end
      end
      expect { described_class.sync_all }.to output(/sync_countries failed: TypeError: boom/).to_stdout
      expect(ran).to eq(DataSyncService::STEPS)
    end
  end
end
