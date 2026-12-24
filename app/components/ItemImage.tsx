import { useState } from "react";
import { getItemImageUrl } from "../lib/items";
import { getRarityLevel, type PullRecord } from "../lib/types";

/** Only decoration: the name of the item always stands next to it. */
export default function ItemImage({ record }: { record: PullRecord }) {
  const url = getItemImageUrl(record);
  const [missing, setMissing] = useState<string | null>(null);
  return (
    <span className={`item-image item-image--${getRarityLevel(record)}`} aria-hidden="true">
      {url && url !== missing
        ? <img src={url} alt="" loading="lazy" onError={() => setMissing(url)} />
        : "✦"}
    </span>
  );
}
