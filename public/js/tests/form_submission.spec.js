import React from 'react';
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { Form } from '../form';
import data from './mock_data/databases.json';
import { AMINO_ACID_SEQUENCE } from './mock_data/sequences';

const admissionMessage = 'The search environment is not accepting searches. Your search was not submitted.';
const originalFetch = global.fetch;
let csrf;
let open;
let log;

beforeEach(() => {
    csrf = document.createElement('meta');
    csrf.name = '_csrf';
    csrf.content = 'synthetic-test-token';
    document.head.appendChild(csrf);
    $.getJSON = (_, callback) => callback(data);
    global.fetch = jest.fn();
    open = jest.spyOn(window, 'open').mockImplementation(() => {});
    log = jest.spyOn(console, 'log').mockImplementation(() => {});
});

afterEach(() => {
    cleanup();
    csrf.remove();
    open.mockRestore();
    log.mockRestore();
    global.fetch = originalFetch;
});

async function enteredForm() {
    const { container } = render(<Form />);
    const query = container.querySelector('textarea[name="sequence"]');
    fireEvent.change(query, { target: { value: AMINO_ACID_SEQUENCE } });
    fireEvent.click(screen.getByRole('heading', { name: /protein databases/i })
        .parentElement.querySelector('button'));
    await waitFor(() => expect(container.querySelector('#method')).not.toBeDisabled());
    const databases = Array.from(container.querySelectorAll('.checkbox-database:checked'))
        .map(input => input.value);
    expect(databases.length).toBeGreaterThan(0);
    return { container, query, databases, form: container.querySelector('form#blast') };
}

function expectRetained(view) {
    expect(view.query.value).toBe(AMINO_ACID_SEQUENCE);
    expect(Array.from(view.container.querySelectorAll('.checkbox-database:checked'))
        .map(input => input.value)).toEqual(view.databases);
}

test('a nonredirected admission503 displays the backend message and preserves the search', async () => {
    fetch.mockResolvedValue({ status: 503, redirected: false, json: async () => ({ message: admissionMessage }) });
    const view = await enteredForm();
    fireEvent.submit(view.form);
    expect(await screen.findByRole('alert')).toHaveTextContent(admissionMessage);
    await waitFor(() => expect(view.container.querySelector('#overlay')).toHaveStyle('display: none'));
    expect(open).not.toHaveBeenCalled();
    expectRetained(view);
    const request = fetch.mock.calls[0][1];
    expect(request.headers.Accept).toBe('application/json');
    expect(request.body.get('sequence')).toBe(AMINO_ACID_SEQUENCE);
    expect(request.body.getAll('databases[]')).toEqual(view.databases);
});

test('nonJSON admission503 uses the fixed message without parsing or inserting HTML', async () => {
    const text = jest.fn();
    fetch.mockResolvedValue({ status: 503, redirected: false, json: async () => { throw new SyntaxError('not JSON'); }, text });
    const view = await enteredForm();
    fireEvent.submit(view.form);
    expect(await screen.findByRole('alert')).toHaveTextContent(admissionMessage);
    expect(text).not.toHaveBeenCalled();
    expectRetained(view);
});

test('a JSON error message is rendered only as text, never executable markup', async () => {
    const message = '<img src="https://example.invalid/should-not-load" onerror="window.injected=true"><script>window.injected=true</script>';
    fetch.mockResolvedValue({ status: 503, redirected: false, json: async () => ({ message }) });
    const view = await enteredForm();
    fireEvent.submit(view.form);
    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toBe(message);
    expect(alert.querySelector('img, script')).toBeNull();
    expect(window.injected).toBeUndefined();
    expect(open).not.toHaveBeenCalled();
});

test('retry clears the visible error immediately and keeps entered data before success', async () => {
    let complete;
    fetch.mockResolvedValueOnce({ status: 503, redirected: false, json: async () => ({ message: admissionMessage }) });
    fetch.mockImplementationOnce(() => new Promise(resolve => { complete = resolve; }));
    const view = await enteredForm();
    fireEvent.submit(view.form);
    await screen.findByRole('alert');
    fireEvent.submit(view.form);
    expect(screen.queryByRole('alert')).toBeNull();
    expect(view.container.querySelector('#overlay')).toHaveStyle('display: block');
    expectRetained(view);
    await act(async () => complete({ status: 200, redirected: true, url: 'http://localhost/synthetic-job' }));
    await waitFor(() => expect(open).toHaveBeenCalledWith('http://localhost/synthetic-job', '_self'));
    expect(fetch).toHaveBeenCalledTimes(2);
    expect(screen.queryByRole('alert')).toBeNull();
});

test.each([false, true])('successful redirected submission preserves the new-tab choice (%s)', async newTab => {
    fetch.mockResolvedValue({ status: 200, redirected: true, url: 'http://localhost/synthetic-job' });
    const view = await enteredForm();
    if (newTab) fireEvent.click(view.container.querySelector('#toggleNewTab'));
    fireEvent.submit(view.form);
    await waitFor(() => expect(open).toHaveBeenCalledWith('http://localhost/synthetic-job', newTab ? '_blank' : '_self'));
    expect(screen.queryByRole('alert')).toBeNull();
    expectRetained(view);
});

test('network rejection displays an honest unconfirmed-submission message and hides overlay', async () => {
    fetch.mockRejectedValue(new TypeError('synthetic lost response'));
    const view = await enteredForm();
    fireEvent.submit(view.form);
    expect(await screen.findByRole('alert')).toHaveTextContent('Unable to confirm whether your search was submitted.');
    await waitFor(() => expect(view.container.querySelector('#overlay')).toHaveStyle('display: none'));
    expectRetained(view);
    expect(open).not.toHaveBeenCalled();
    expect(fetch).toHaveBeenCalledTimes(1);
});

test.each([
    [400, { title: 'Input error', message: 'See <a>details</a>', more_info: 'Unsupported or duplicate BLAST option -outfmt' },
        'Unsupported or duplicate BLAST option -outfmt'],
    [422, { message: 'Invalid <strong>database</strong>' }, 'Invalid <strong>database</strong>'],
    [500, { message: 'Private server details' }, 'Search submission could not be confirmed.']
])('shows the appropriate message for HTTP %s without losing the form', async (status, error, expected) => {
    fetch.mockResolvedValue({ status, redirected: false, json: async () => error });
    const view = await enteredForm();
    fireEvent.submit(view.form);
    const alert = await screen.findByRole('alert');
    expect(alert).toHaveTextContent(expected);
    expect(alert.querySelector('a, strong')).toBeNull();
    expect(alert).not.toHaveTextContent('Private server details');
    expectRetained(view);
    expect(open).not.toHaveBeenCalled();
});
