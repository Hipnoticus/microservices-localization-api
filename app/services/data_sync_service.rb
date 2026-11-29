# frozen_string_literal: true

require 'httparty'
require 'json'

# Syncs country/state/city data from public APIs
# Sources:
#   - Countries: dr5hn/countries-states-cities-database (GitHub; REST Countries until 2026-11-28)
#   - Brazilian states/cities: IBGE API (https://servicodados.ibge.gov.br)
#   - International states: dr5hn/countries-states-cities-database (GitHub)
class DataSyncService
  COUNTRIES_JSON_URL = 'https://raw.githubusercontent.com/dr5hn/countries-states-cities-database/master/json/countries.json'
  IBGE_STATES_URL = 'https://servicodados.ibge.gov.br/api/v1/localidades/estados?orderBy=nome'
  IBGE_CITIES_URL = 'https://servicodados.ibge.gov.br/api/v1/localidades/estados/%s/municipios?orderBy=nome'
  # Comprehensive states JSON from dr5hn GitHub (reliable, updated regularly)
  STATES_JSON_URL = 'https://raw.githubusercontent.com/dr5hn/countries-states-cities-database/master/json/states.json'
  CITIES_JSON_URL = 'https://countriesnow.space/api/v0.1/countries'

  # DF Administrative Regions (IBGE only returns Brasília as the single municipality)
  DF_ADMINISTRATIVE_REGIONS = [
    'Brasília', 'Gama', 'Taguatinga', 'Brazlândia', 'Sobradinho', 'Planaltina',
    'Paranoá', 'Núcleo Bandeirante', 'Ceilândia', 'Guará', 'Cruzeiro',
    'Samambaia', 'Santa Maria', 'São Sebastião', 'Recanto das Emas',
    'Lago Sul', 'Riacho Fundo', 'Lago Norte', 'Candangolândia',
    'Águas Claras', 'Riacho Fundo II', 'Sudoeste/Octogonal', 'Varjão',
    'Park Way', 'SCIA/Estrutural', 'Sobradinho II', 'Jardim Botânico',
    'Itapoã', 'SIA', 'Vicente Pires', 'Fercal', 'Sol Nascente/Pôr do Sol',
    'Arniqueira'
  ].freeze

  STEPS = %i[sync_countries sync_brazilian_states_and_cities sync_df_administrative_regions
             sync_international_states sync_international_cities].freeze

  # Each step runs even when an earlier one fails, so one broken source no longer stops the rest.
  def self.sync_all
    failed = STEPS.reject do |step|
      send(step)
      true
    rescue StandardError => e
      puts "[DataSync] #{step} failed: #{e.class}: #{e.message}"
      false
    end
    puts "[DataSync] Sync complete at #{Time.now}#{failed.empty? ? '' : " (failed: #{failed.join(', ')})"}"
  end

  # Maps one dr5hn country entry onto Country fields; nil when it has no ISO alpha-2 code.
  # phonecode comes as "55", "1" or "1-684"; stored as "+55", "+1", "+1684" (as before).
  def self.country_attributes(c)
    return nil unless c.is_a?(Hash)

    code = c['iso2'].to_s.upcase
    return nil unless code.length == 2

    digits = c['phonecode'].to_s.gsub(/\D/, '')
    name = c['name'].to_s
    {
      code: code,
      code3: c['iso3'].to_s,
      name: name,
      native_name: c['native'].to_s.empty? ? name : c['native'].to_s,
      phone_code: digits.empty? ? '' : "+#{digits}",
      currency: c['currency'].to_s,
      region: c['region'].to_s,
      subregion: c['subregion'].to_s,
      flag_emoji: c['emoji'].to_s
    }
  end

  # REST Countries took v1-v4 down in November 2026 (every call answers 200 with
  # {"success":false,...}; v5 needs an account and API key), and iterating that Hash raised
  # "no implicit conversion of String into Integer", which also stopped the states and cities sync.
  # Countries now come from the same dr5hn database as the states (no key). A record that already
  # exists keeps its name and native name: they came from REST Countries, other code matches cities
  # by them (CountriesNow), and the forms show them. 2026-11-28
  def self.sync_countries
    puts '[DataSync] Syncing countries from dr5hn database...'
    response = HTTParty.get(COUNTRIES_JSON_URL, timeout: 60)
    return puts "[DataSync] Failed to fetch countries: HTTP #{response.code}" unless response.success?

    data = JSON.parse(response.body)
    return puts '[DataSync] Countries response is not a list, skipping countries' unless data.is_a?(Array)

    count = 0
    data.each do |c|
      attrs = country_attributes(c)
      next unless attrs

      Country.find_or_initialize_by(code: attrs[:code]).tap do |country|
        keep_names = country.persisted? && !country.name.to_s.empty?
        country.code3 = attrs[:code3]
        country.name = attrs[:name] unless keep_names
        country.native_name = attrs[:native_name] unless keep_names && !country.native_name.to_s.empty?
        country.phone_code = attrs[:phone_code]
        country.currency = attrs[:currency]
        country.region = attrs[:region]
        country.subregion = attrs[:subregion]
        country.flag_emoji = attrs[:flag_emoji]
        country.save!
        count += 1
      end
    end

    puts "[DataSync] #{count} countries synced"
  end

  def self.sync_brazilian_states_and_cities
    puts '[DataSync] Syncing Brazilian states and cities from IBGE...'
    brazil = Country.find_by(code: 'BR')
    return puts '[DataSync] Brazil not found in countries' unless brazil

    response = HTTParty.get(IBGE_STATES_URL, timeout: 30)
    return puts '[DataSync] Failed to fetch IBGE states' unless response.success?

    states = JSON.parse(response.body)
    states.each do |s|
      State.find_or_initialize_by(code: s['sigla'], country_code: 'BR').tap do |state|
        state.name = s['nome']
        state.country = brazil
        state.save!
      end

      cities_response = HTTParty.get(format(IBGE_CITIES_URL, s['id']), timeout: 30)
      next unless cities_response.success?

      cities = JSON.parse(cities_response.body)
      state_record = State.find_by(code: s['sigla'], country_code: 'BR')

      cities.each do |c|
        City.find_or_initialize_by(name: c['nome'], state_code: s['sigla'], country_code: 'BR').tap do |city|
          city.state = state_record
          city.save!
        end
      end

      puts "[DataSync] BR/#{s['sigla']}: #{cities.length} cities"
    end

    puts "[DataSync] Brazilian sync complete: #{State.where(country_code: 'BR').count} states, #{City.where(country_code: 'BR').count} cities"
  end

  def self.sync_international_states
    puts '[DataSync] Syncing international states from dr5hn database...'

    response = HTTParty.get(STATES_JSON_URL, timeout: 60)
    unless response.success?
      puts '[DataSync] Failed to fetch states JSON, skipping international sync'
      return
    end

    all_states = JSON.parse(response.body)
    synced_countries = 0

    # Group by country code
    by_country = all_states.group_by { |s| s['country_code'] }

    by_country.each do |iso2, states_data|
      next unless iso2 && iso2.length == 2
      next if iso2 == 'BR' # Brazil handled by IBGE

      country = Country.find_by(code: iso2)
      next unless country

      states_data.each do |s|
        code = s['state_code'] || s['iso2'] || s['name']&.slice(0, 8)&.upcase
        next unless code && s['name']

        begin
          State.find_or_initialize_by(code: code, country_code: iso2).tap do |state|
            state.name = s['name']
            state.country = country
            state.save!
          end
        rescue Mongo::Error::OperationFailure
          # Skip duplicates silently
        end
      end

      synced_countries += 1
    end

    total_intl = State.where(:country_code.ne => 'BR').count
    puts "[DataSync] International states synced for #{synced_countries} countries (#{total_intl} non-BR states)"
  rescue StandardError => e
    puts "[DataSync] International sync error: #{e.message}"
  end

  def self.sync_df_administrative_regions
    puts '[DataSync] Adding DF administrative regions...'
    state_record = State.find_by(code: 'DF', country_code: 'BR')
    return puts '[DataSync] DF state not found' unless state_record

    count = 0
    DF_ADMINISTRATIVE_REGIONS.each do |name|
      City.find_or_initialize_by(name: name, state_code: 'DF', country_code: 'BR').tap do |city|
        city.state = state_record
        city.save!
        count += 1
      end
    end
    puts "[DataSync] DF: #{count} administrative regions synced"
  end

  def self.sync_international_cities
    puts '[DataSync] Syncing international cities from CountriesNow API...'

    response = HTTParty.get(CITIES_JSON_URL, timeout: 60)
    unless response.success?
      puts "[DataSync] Failed to fetch cities from CountriesNow: #{response.code}"
      return
    end

    data = JSON.parse(response.body)
    countries_data = data['data']
    return puts '[DataSync] No data in CountriesNow response' unless countries_data

    count = 0
    countries_data.each do |entry|
      country_name = entry['country']
      cities_list = entry['cities'] || []
      next if cities_list.empty?

      # Find country by name
      country = Country.where(name: /^#{Regexp.escape(country_name)}$/i).first
      next unless country
      next if country.code == 'BR' # Brazil handled by IBGE + DF regions

      # Get the first state for this country as fallback (countriesnow doesn't provide state per city)
      default_state = State.where(country_code: country.code).first
      state_code = default_state&.code || 'N/A'

      cities_list.each do |city_name|
        next if city_name.nil? || city_name.strip.empty?

        begin
          City.find_or_initialize_by(name: city_name.strip, country_code: country.code).tap do |city|
            city.state_code ||= state_code
            city.state = default_state if default_state && city.state.nil?
            city.save!
            count += 1
          end
        rescue Mongo::Error::OperationFailure
          # Skip duplicates
        end
      end
    end

    puts "[DataSync] #{count} international cities synced"
  rescue StandardError => e
    puts "[DataSync] International cities sync error: #{e.message}"
  end
end
