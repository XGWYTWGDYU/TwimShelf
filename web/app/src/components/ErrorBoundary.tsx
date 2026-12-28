import { Component, type ErrorInfo, type ReactNode } from 'react';
import { L } from '@twimshelf/core';
import { recordError } from '../lib/diagnostics';
import { Button, Empty } from './ui';

/** An error while drawing: without this React takes the whole page away and leaves it white. */
export class ErrorBoundary extends Component<{ children: ReactNode }, { error?: Error }> {
  state: { error?: Error } = {};
  static getDerivedStateFromError(error: Error) { return { error }; }
  componentDidCatch(error: Error, info: ErrorInfo) { recordError('ui', error, `\n${info.componentStack ?? ''}`); }
  render() {
    if (!this.state.error) return this.props.children;
    return <Empty title={L('app.brokenPage')}>
      <span>{this.state.error.message}</span>
      <Button onClick={() => location.reload()}>{L('app.reload')}</Button>
    </Empty>;
  }
}
