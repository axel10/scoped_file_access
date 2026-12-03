package com.axel10.scoped_file_access

import kotlin.test.Test
import kotlin.test.assertNotNull

internal class ScopedFileAccessPluginTest {
    @Test
    fun plugin_canBeInstantiated() {
        val plugin = ScopedFileAccessPlugin()
        assertNotNull(plugin)
    }
}
