describe 'Private local results', type: :feature, js: true do
  include CapybaraHelpers
  before :all do
    # A legacy setting must not re-enable removed sharing behavior.
    SequenceServer.init(database_dir: "#{__dir__}/../database/v5",
                        cloud_share_url: 'http://localhost:3000/v1/shared-job')
  end

  let(:protein_query) { File.read File.join(__dir__, '..', 'sequences', 'protein_query.fa') }
  let(:protein_databases) { ['Sinvicta 2-2-3 prot subset'] }

  it 'keeps the local copy link and exposes no cloud or email export controls' do
    perform_search(query: protein_query, databases: protein_databases)
    expect(page).to have_css('#copyURL')
    expect(page).not_to have_button('Share to cloud')
    expect(page).not_to have_css('#sendEmail')
    expect(page).not_to have_css('a[href^="mailto:"]')
  end

  it 'loads all report resources from this server' do
    perform_search(query: protein_query, databases: protein_databases)
    external = page.evaluate_script(<<~JS)
      performance.getEntriesByType('resource').map(entry => entry.name)
        .filter(name => new URL(name, location.href).origin !== location.origin)
    JS
    expect(external).to eq([])
  end

  it 'returns 404 for the removed cloud upload route with a valid CSRF token' do
    perform_search(query: protein_query, databases: protein_databases)
    status = page.evaluate_async_script(<<~JS)
      const done = arguments[0];
      const body = new URLSearchParams({_csrf: document.querySelector('meta[name="_csrf"]').content});
      fetch('cloud_share', {method: 'POST', body, credentials: 'same-origin'})
        .then(response => done(response.status), () => done(-1));
    JS
    expect(status).to eq(404)
  end
end
