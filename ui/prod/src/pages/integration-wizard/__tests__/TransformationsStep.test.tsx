// SPDX-License-Identifier: AGPL-3.0-or-later
import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';

import { TransformationsStep } from '../TransformationsStep';
import { initialState } from '../wizard-state';

function renderStep() {
  const onUpdate = vi.fn();
  const view = render(
    <TransformationsStep
      formData={{ ...initialState.formData, sourceFields: ['hostname'], sampleData: [{ hostname: 'a' }] }}
      onUpdate={onUpdate}
    />,
  );
  return { ...view, onUpdate };
}

describe('TransformationsStep builder dialog', () => {
  // The wizard wraps this step in a card that carries `backdrop-filter` (via
  // glossyCard) and `overflow: hidden`. A `position: fixed` descendant of an
  // element with `backdrop-filter` is positioned against THAT element, not the
  // viewport, and is then clipped by its overflow - so the builder rendered as
  // a clipped sliver inside the card. jsdom applies no CSS, so assert the
  // structural fix: the dialog lives outside the step's own DOM subtree.
  it('renders the builder in a portal on document.body, outside the step container', () => {
    const { container } = renderStep();

    fireEvent.click(screen.getByRole('button', { name: /create transformation/i }));

    const dialog = screen.getByRole('dialog');
    expect(container.contains(dialog)).toBe(false);
    expect(document.body.contains(dialog)).toBe(true);
  });

  it('removes the dialog from the document when cancelled', () => {
    renderStep();

    fireEvent.click(screen.getByRole('button', { name: /create transformation/i }));
    expect(screen.getByRole('dialog')).toBeInTheDocument();

    fireEvent.keyDown(document, { key: 'Escape' });
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
  });
});
