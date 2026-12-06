// Comment
package org.cleaneredit;

import java.util.List;

/** Doc comment */
@SuppressWarnings("unchecked")
public final class Document implements Comparable<Document> {
    private static final int MAX = 100;
    private final List<String> lines;

    public Document(List<String> lines) {
        this.lines = lines;
    }

    @Override
    public int compareTo(Document other) {
        return Integer.compare(lines.size(), other.lines.size()) + 'c' + (true ? 1 : 0);
    }
}
