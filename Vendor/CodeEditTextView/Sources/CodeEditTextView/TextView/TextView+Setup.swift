//
//  TextView+Setup.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 9/15/23.
//

import AppKit

extension TextView {
    func setUpLayoutManager(lineHeightMultiplier: CGFloat, wrapLines: Bool) -> TextLayoutManager {
        TextLayoutManager(
            textStorage: textStorage,
            lineHeightMultiplier: lineHeightMultiplier,
            wrapLines: wrapLines,
            textView: self,
            delegate: self
        )
    }

    func setUpSelectionManager() -> TextSelectionManager {
        TextSelectionManager(
            layoutManager: layoutManager,
            textStorage: textStorage,
            textView: self,
            delegate: self
        )
    }

    func setUpScrollListeners(scrollView: NSScrollView) {
        for observer in scrollObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        scrollObservers.removeAll()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollViewWillStartScroll),
            name: NSScrollView.willStartLiveScrollNotification,
            object: scrollView
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollViewDidEndScroll),
            name: NSScrollView.didEndLiveScrollNotification,
            object: scrollView
        )

        let boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            self?.updatedViewport(self?.visibleRect ?? .zero)
        }

        let frameObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            self?.updatedViewport(self?.visibleRect ?? .zero)
        }

        scrollObservers = [boundsObserver, frameObserver]
    }

    @objc func scrollViewWillStartScroll() {
        if #available(macOS 14.0, *) {
            inputContext?.textInputClientWillStartScrollingOrZooming()
        }
    }

    @objc func scrollViewDidEndScroll() {
        if #available(macOS 14.0, *) {
            inputContext?.textInputClientDidEndScrollingOrZooming()
        }
    }
}
