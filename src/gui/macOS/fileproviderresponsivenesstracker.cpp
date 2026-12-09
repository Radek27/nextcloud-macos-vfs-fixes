/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "fileproviderresponsivenesstracker.h"

namespace OCC::Mac
{

FileProviderResponsivenessTracker::Change FileProviderResponsivenessTracker::recordCheck(const QString &domainIdentifier, const bool answered)
{
    if (answered) {
        _failedChecks.remove(domainIdentifier);
        return _reported.remove(domainIdentifier) ? Change::BecameResponsive : Change::None;
    }

    const auto failedChecks = ++_failedChecks[domainIdentifier];
    if (failedChecks < failedChecksBeforeReport || _reported.contains(domainIdentifier)) {
        return Change::None;
    }

    _reported.insert(domainIdentifier);
    return Change::BecameUnresponsive;
}

bool FileProviderResponsivenessTracker::isReportedUnresponsive(const QString &domainIdentifier) const
{
    return _reported.contains(domainIdentifier);
}

void FileProviderResponsivenessTracker::forget(const QString &domainIdentifier)
{
    _failedChecks.remove(domainIdentifier);
    _reported.remove(domainIdentifier);
}

} // namespace OCC::Mac
