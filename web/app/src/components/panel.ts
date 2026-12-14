// Whether a page is shown inside the settings panel (Claude's floating settings view), and
// whether it is a level below one of the panel's own places (it then gets a Back button).
import { createContext, useContext } from 'react';

export const PanelContext = createContext<{ nested: boolean } | null>(null);

export function usePanel(): { nested: boolean } | null {
  return useContext(PanelContext);
}
