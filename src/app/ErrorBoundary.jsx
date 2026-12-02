import { Component } from 'react';
import { TriangleAlert } from 'lucide-react';

const RELOAD_KEY = 'akk.hub.chunkReload';
/** At most one automatic reload per minute, so a file that is really gone can't loop. */
const RELOAD_GAP_MS = 60_000;

/**
 * A screen's file failed to load (usually a new version was deployed while this tab was open).
 * The server answers a missing file with the web page, which the browser may cache under the
 * script's address, so fetch it again past the cache before reloading.
 */
async function reloadForStaleFile(message) {
    try {
        if (Date.now() - Number(sessionStorage.getItem(RELOAD_KEY) || 0) < RELOAD_GAP_MS) return;
        sessionStorage.setItem(RELOAD_KEY, String(Date.now()));
    } catch {
        return;
    }
    const url = message.match(/https?:\/\/\S+\.(?:js|css)/)?.[0];
    if (url) await fetch(url, { cache: 'reload' }).catch(() => {});
    window.location.reload();
}

/**
 * Keeps one broken screen from blanking the whole app. Shows what failed and a reload button;
 * a stale lazy chunk after a deploy is retried with a full reload.
 */
export default class ErrorBoundary extends Component {
    constructor(props) {
        super(props);
        this.state = { error: null };
    }

    static getDerivedStateFromError(error) {
        return { error };
    }

    componentDidCatch(error, info) {
        console.error(`[ErrorBoundary${this.props.label ? `:${this.props.label}` : ''}]`, error, info?.componentStack);
        const msg = String(error?.message || '');
        if (/Failed to fetch dynamically imported module|Importing a module script failed|Unable to preload CSS/i.test(msg)) {
            void reloadForStaleFile(msg);
        }
    }

    render() {
        if (!this.state.error) return this.props.children;
        return (
            <div className="g-main">
                <div className="g-card g-card--pad">
                    <div className="g-empty" style={{ '--tone': 'var(--g-danger)', '--tone-soft': 'var(--g-danger-soft)' }}>
                        <span className="g-empty__icon">
                            <TriangleAlert aria-hidden />
                        </span>
                        <p className="g-empty__title">This screen hit a problem</p>
                        <p className="g-empty__text">
                            {this.props.label ? `${this.props.label}: ` : ''}
                            {String(this.state.error?.message || this.state.error)}
                        </p>
                        <div className="mt-2 flex gap-2">
                            <button type="button" className="g-btn g-btn--secondary g-btn--sm" onClick={() => window.history.back()}>
                                Go back
                            </button>
                            <button type="button" className="g-btn g-btn--primary g-btn--sm" onClick={() => window.location.reload()}>
                                Reload
                            </button>
                        </div>
                    </div>
                </div>
            </div>
        );
    }
}
